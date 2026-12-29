// AppStateStore+ProjectWriteXPC.swift

import BattyXPCCore
import Foundation

/// Why nothing was saved. `message` is for a `batty` on this Mac: it can hold a local folder or
/// another Project's name. A program on a server is told only what `kind` stands for.
struct ProjectWriteFailure: Error, ExpressibleByStringInterpolation {
    enum Kind: Equatable {
        case other
        case nameTaken
        /// The terminals' folder on the asking server isn't known.
        case unclearFolder
        /// An edit from a Session that also has Tabs on another computer.
        case tabsElsewhere
        /// Something in the stored layout, or a startup command, would go.
        case layoutLoss
        /// The Project doesn't open on the asking server.
        case opensElsewhere
        case changedMeanwhile
        /// The asking terminal lost its place meanwhile.
        case controlLost
        case turnedOff
    }

    let kind: Kind
    let message: String

    init(_ kind: Kind, _ message: String = "") {
        self.kind = kind
        self.message = message
    }

    init(stringLiteral value: String) { self.init(.other, value) }
}

/// A write that a program in a terminal on `server` asked for. Nobody looks at it before it is
/// saved, so on top of the local rules the server never gets a say in anything on this Mac: a
/// Project it creates, or whose layout or folder it changes, opens on that server only, and names
/// no folder here.
struct ProgramProjectWrite {
    let server: RemoteServerRef
    let askingTabID: UUID
    /// The folder the program runs in.
    var callerFolder: String?
    /// Its picture, copied into the Projects folder already.
    var imagePath: String?
    /// Whether the request still holds. Asked after the last wait.
    let refusal: @MainActor () -> ProjectWriteFailure.Kind?

    func isHome(of project: Project) -> Bool {
        project.opensRemotely && project.remote?.serverKeyHash == server.pin
    }

    /// What it may save of its Session.
    var part: SessionServerPart { SessionServerPart(pin: server.pin, askingTabID: askingTabID, asking: asking) }

    var asking: AskingFolder? { callerFolder.map { AskingFolder(tabID: askingTabID, folder: $0) } }

    /// How many terminal Tabs of `session` aren't on the server: the sum of `otherTabs` in
    /// `session.info`.
    @MainActor
    func tabsElsewhere(in session: SessionRuntime) -> Int {
        SessionTerminalHome.terminalTabs(of: session.tree).count - SessionTerminalHome.terminalTabs(of: session.tree, on: server.pin).count
    }

    @MainActor
    func viewsElsewhere(in session: SessionRuntime) -> Int {
        session.tree.allPanes.count { $0.kind != .terminal && $0.source.server?.pin != server.pin }
    }
}

/// What a write stored, and what only a caller on this Mac is told of it.
struct WrittenProject {
    let previous: Project?
    let saved: Project
    /// For a program: how many Tabs on other computers a new Project was made without, and how
    /// many Tabs on the server it opens in its own folder, since theirs isn't inside that.
    var tabsLeftOut = 0
    var tabsOutsideFolder = 0
    /// For a program: how many views that don't read the server were left out.
    var viewsLeftOut = 0
    /// What was asked to be saved. `saved` can have another Mac's changes too.
    fileprivate let asked: Project
    fileprivate let notes: [String]
    fileprivate let validate: @MainActor ((String) -> FolderPresence) -> ProjectEditorValidation
}

extension AppStateStore {
    /// The `projectCreate` verb. Never overwrites, never pre-approves
    /// startup commands, and saves nothing when any step fails.
    func createProjectForXPC(_ request: ProjectWriteRequest) async -> CLIOutcome<ProjectWriteReply> {
        await writeProjectForXPC(request, editing: nil)
    }

    /// The `projectEdit` verb: only the given fields change, then open
    /// Sessions pick them up as they do after an editor save.
    func editProjectForXPC(_ request: ProjectWriteRequest) async -> CLIOutcome<ProjectWriteReply> {
        if let problem = projectFileProblemForXPC() { return .failure(problem) }
        let target = (request.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let stored = UUID(uuidString: target).flatMap(projectStore.project(id:)) ?? projectStore.project(named: target) else {
            return .failure(Self.unknownProjectMessage(target, names: projectStore.projects.map(\.name)))
        }
        return await writeProjectForXPC(request, editing: stored.id)
    }

    /// A rename must not suggest editing the other Project, so only a create
    /// points at `project edit`.
    static func nameClashMessage(_ clash: Project, isOpen: Bool, creating: Bool, fromSession: Bool) -> String {
        let head = "a Project named \"\(clash.name)\" already exists (id \(clash.id.uuidString), root \(clash.hasLocalFolder ? clash.rootPath : clash.displayFolder(homeDirectory: NSHomeDirectory())), \(isOpen ? "open" : "not open"))"
        guard creating else { return head + "; pick another name" }
        return head + "; change it with batty project edit \(clash.id.uuidString)\(fromSession ? " --from-session" : ""), or pick another name"
    }

    /// Saves a new Project, or an edit of the one with `storedID`, and brings the open Sessions up
    /// to date. The only writer behind `project create` and `project edit`. `program` is nil for
    /// the user's own `batty`.
    func writeProject(
        _ request: ProjectWriteRequest, editing storedID: UUID?, for program: ProgramProjectWrite? = nil
    ) async -> Result<WrittenProject, ProjectWriteFailure> {
        if let problem = projectFileProblemForXPC() { return .failure("\(problem)") }

        // Only a request that touches the remote passes the gate, so a plain
        // edit of a remote Project works with the opt-in off.
        if request.hasRemoteFields, let refusal = remoteCLIRefusal() { return .failure("remote: \(refusal.message)") }
        // Settled before the waits, because the focus may move during them.
        var sessionID: UUID?
        if case .fromSession(let id) = request.layout {
            sessionID = id ?? request.callerSessionID ?? focusedSessionIDFallback()
            guard sessionID.flatMap({ self.session(id: $0) }) != nil else { return .failure("unknown session id") }
        }
        var document: ProjectLayoutDocument?
        if case .document(let value) = request.layout {
            do { try value.check(flags: featureFlags) } catch { return .failure("\(error.message)") }
            document = value
        }

        var remoteServer: RemoteServerRef?
        if let program {
            // Matched already, against that server only.
            remoteServer = program.server
        } else if let typed = request.remoteServer {
            switch await remoteCLIServers(named: typed) {
            case .failure(let error): return .failure("remote: \(error.message)")
            case .success(let servers): remoteServer = servers.first
            }
        }

        var references = document?.imageReferences() ?? []
        let projectReference: ProjectBackgroundReference?? = switch request.background {
        case nil: nil
        case .none?: .some(nil)
        case .hosted(let set, let title)?: .hosted(set: set, title: title)
        case .hostedID(let id)?: .hostedID(id)
        case .myImage(let digest)?: .myImage(digest: digest)
        case .file(let path)?: .file(path)
        }
        if case .some(.some(let reference)) = projectReference, !references.contains(reference) { references.append(reference) }
        var resolved: [ProjectBackgroundReference: ResolvedProjectImage] = [:]
        switch await resolveBackgroundImages(references, importer: projectBackgrounds.importer, destination: "the Project") {
        case .success(let images): resolved = images
        case .failure(let message): return .failure("\(message)")
        }

        // A new Project's draft suggests a name from what is known of its root.
        if program == nil, storedID == nil, request.name == nil, let asked = sessionID.flatMap({ self.session(id: $0) }),
           let root = request.rootPath.flatMap({ $0.hasPrefix("/") ? Project.standardizedRoot($0) : nil }) ?? SessionProjectCapture.derivedRoot(of: asked.tree) {
            _ = await localFolders.names(of: root)
        }

        // Before the stored Project and the Session are read.
        var links = FolderLinks()
        if let sessionID {
            let isEdit = storedID != nil
            links = await folderLinks { [self] links in
                guard let session = self.session(id: sessionID) else { return FolderQuestions() }
                guard isEdit else {
                    return SaveSessionAsProject.questions(
                        for: session, destination: .newProject, place: Self.newProjectPlace(for: session, request: request, server: remoteServer, program: program), store: self, links: links)
                }
                guard let stored = storedID.flatMap({ self.projectStore.project(id: $0) }) else { return FolderQuestions() }
                let placed = Self.placed(stored, by: request, server: remoteServer)
                let sessionRemote = Self.sessionRemote(of: session, stored: stored, placed: placed, request: request)
                return SaveSessionAsProject.questions(for: session, onto: placed, sessionRemote: sessionRemote, asking: program?.asking, store: self, links: links)
            }
        }

        // No `await` from here to the save: the Project is read, changed and
        // saved in one stretch, so nothing saved during the waits is undone.
        if let problem = projectFileProblemForXPC() { return .failure("\(problem)") }
        if let refusal = program?.refusal() { return .failure(ProjectWriteFailure(refusal)) }
        var stored: Project?
        if let storedID {
            guard let current = projectStore.project(id: storedID) else {
                return .failure(ProjectWriteFailure(.changedMeanwhile, "the Project was deleted while its image was loading; nothing was saved"))
            }
            if let program, request.hasRemoteFields || sessionID != nil, !program.isHome(of: current) {
                return .failure(ProjectWriteFailure(.opensElsewhere))
            }
            stored = current
        }

        var base: Project
        var rootNeedsChoosing = false
        var captureNotes: [ProjectEditorField: String] = [:]
        var captureOrigins = CaptureOrigins()
        var leftOutViews: [SessionProjectCapture.LeftOutView] = []
        var sessionSource: ProjectSessionSource?
        var mergedSource: ProjectSessionSource?
        var keptLayoutWarning: String?
        var tabsLeftOut = 0
        var tabsOutsideFolder = 0
        var viewsLeftOut = 0
        if let sessionID {
            guard let session = self.session(id: sessionID) else {
                return .failure("unknown session id")
            }
            tabsLeftOut = program?.tabsElsewhere(in: session) ?? 0
            // The Project may have them, and an edit would take them away.
            if stored != nil, tabsLeftOut > 0 { return .failure(ProjectWriteFailure(.tabsElsewhere)) }
            if var kept = stored {
                let placed = Self.placed(kept, by: request, server: remoteServer)
                let sessionRemote = Self.sessionRemote(of: session, stored: kept, placed: placed, request: request)
                var draft = SaveSessionAsProject.draft(for: session, onto: placed, sessionRemote: sessionRemote, asking: program?.asking, store: self, links: links)
                let captured = draft.makeProject().layout
                switch Self.settleSessionLayout(&draft, stored: kept, placed: placed) {
                case .failure(let message): return .failure(ProjectWriteFailure(.layoutLoss, message))
                case .success(let warning): keptLayoutWarning = warning
                }
                if let commands = request.startupCommands, !Self.isSameTab(forFirst: commands.count, of: draft.makeProject().layout, asIn: captured) {
                    return .failure("startup-commands: the Project's Tabs were changed after this Session was opened, so Batty can't tell which Tab each --startup-command is for, and nothing was saved. \(Self.settleHint)")
                }
                // Only the layout is saved, so the rest of the Session is still
                // compared with what it was.
                let older = session.projectBase(for: kept.id) ?? kept
                sessionSource = draft.sessionSource?.savingOnlyLayout(older: older)
                mergedSource = draft.mergedSource?.savingOnlyLayout(older: older)
                captureNotes = draft.captureNotes
                captureOrigins = draft.captureOrigins
                // Only the layout is taken, so the Project keeps its own image.
                captureNotes[.background] = nil
                leftOutViews = draft.leftOutViews
                if program != nil { viewsLeftOut = leftOutViews.count }
                kept.layout = draft.makeProject().layout
                base = kept
            } else {
                // No name is looked up in a folder on this Mac for a program.
                let noName: @MainActor (String) -> String? = { _ in nil }
                var draft = SaveSessionAsProject.draft(
                    for: session, destination: .newProject,
                    place: Self.newProjectPlace(for: session, request: request, server: remoteServer, program: program), store: self, links: links,
                    nameForRoot: program == nil ? nil : noName)
                if let program {
                    draft.rootPath = ""
                    draft.rootNeedsChoosing = false
                    // The look and the commands of a Project that doesn't open on the server.
                    func isWithheld(_ part: SessionLook) -> Bool { tabsLeftOut > 0 && !lookIsGiven(part, of: session, to: program.server.pin) }
                    if isWithheld(.color) { (draft.color, draft.customColorHex) = (.blue, nil) }
                    if isWithheld(.symbol) { (draft.symbol, draft.customSymbolName) = (.folder, nil) }
                    if session.projectID != nil, isWithheld(.name) {
                        draft.layout.root = draft.layout.root.mappingPanes { _, pane in
                            var pane = pane
                            for index in pane.tabs.indices { pane.tabs[index].startupCommand = nil }
                            return pane
                        }
                    }
                    // An automatic name may come from the files of a local Tab that has closed.
                    if !session.titleOverride || isWithheld(.name) {
                        let home = SessionTerminalHome.serverHome(of: SessionTerminalHome.terminalTabs(of: session.tree, on: program.server.pin), asking: program.asking)
                        let name = draft.remote.flatMap { SessionProjectCapture.nameForRemoteFolder($0.rootPath, serverHome: home) }
                        draft.name = SessionProjectCapture.uniqueName(name ?? ProjectEditorViewModel.untitledName, among: projectStore.projects.map(\.name))
                    }
                }
                // The next Tab in a Session that a new Project takes over opens on the server, and
                // the user's other Tabs are in this one.
                if tabsLeftOut == 0 { sessionSource = draft.sessionSource }
                base = draft.makeProject()
                base.isShared = false
                base.approvedCommandsHash = nil
                base.approvedHereHash = nil
                rootNeedsChoosing = draft.rootNeedsChoosing && request.rootPath == nil
                captureNotes = draft.captureNotes
                captureOrigins = draft.captureOrigins
                leftOutViews = draft.leftOutViews
                viewsLeftOut = program?.viewsElsewhere(in: session) ?? 0
                if program != nil, request.remoteRoot == nil {
                    tabsOutsideFolder = captureNotes.keys.count { field in
                        guard case .tabDirectory = field else { return false }
                        return !captureOrigins.unknownFolders.contains(field)
                    }
                }
                if remoteServer != nil { captureNotes[.remoteServer] = nil }
            }
        } else if let stored {
            base = stored
        } else {
            base = Project(name: request.name ?? "", rootPath: request.rootPath ?? "", runStartupCommandsOnOpen: true, isShared: false)
        }

        var imagePath: String?? = switch projectReference {
        case nil: nil
        case .some(nil): .some(nil)
        case .some(.some(let reference)): .some(resolved[reference]?.path)
        }
        if let path = program?.imagePath { imagePath = .some(path) }
        var project: Project
        do {
            project = try ProjectWriteBuilder.apply(request, to: base, imagePath: imagePath)
            // Before the remote is applied, which fills in the Remote folder from the root.
            if rootNeedsChoosing, request.clearRemote != true, request.remoteServer != nil || project.remote != nil {
                project.rootPath = ""
                rootNeedsChoosing = false
            }
            project = try ProjectWriteBuilder.applyRemote(request, server: remoteServer, to: project, home: NSHomeDirectory())
            if let document {
                project.layout = try document.makeLayout(images: resolved, flags: featureFlags)
            }
            if let commands = request.startupCommands {
                project.layout = try ProjectWriteBuilder.assign(startupCommands: commands, to: project.layout)
            }
        } catch let error as ProjectWriteError {
            return .failure("\(error.message)")
        } catch let error as ProjectLayoutMappingError {
            return .failure("\(error.message)")
        } catch {
            return .failure("\(error.localizedDescription)")
        }
        // Whatever the Session and the request came to.
        if let program, stored == nil || request.hasRemoteFields || sessionID != nil, !program.isHome(of: project) {
            return .failure(ProjectWriteFailure(.unclearFolder))
        }

        var startupCommandWarning: String?
        if let sessionSource = sessionSource ?? mergedSource, let stored {
            let missing = stored.startupCommands(missingFrom: project.layout)
            if !missing.isEmpty {
                if program != nil { return .failure(ProjectWriteFailure(.layoutLoss)) }
                let places = missing.map { "Pane \($0.paneIndex + 1) \u{00B7} Tab \($0.tabIndex + 1)" }.joined(separator: ", ")
                let unsure = session(id: sessionSource.sessionID)?.tree.allPanes.contains { $0.tabs.contains { $0.startupCommandRecord != .sure } } ?? true
                if unsure, request.startupCommands == nil {
                    return .failure("startup-commands: Batty can't tell which Tab of this Session has the startup command saved for \(places), so nothing was saved; use Update Project in Batty, which shows the commands, or pass --startup-command for each Tab")
                }
                startupCommandWarning = "startup-commands: no Tab has the startup command that was saved for \(places), so the Project no longer has it"
            }
        }

        if let clash = projectStore.projects.first(where: { $0.id != project.id && $0.name.lowercased() == project.name.lowercased() }) {
            return .failure(ProjectWriteFailure(.nameTaken, Self.nameClashMessage(clash, isOpen: openProjectIDs.contains(clash.id), creating: stored == nil, fromSession: sessionID != nil)))
        }
        let projectBackgrounds = self.projectBackgrounds
        func validate(_ project: Project, presence: (String) -> FolderPresence) -> ProjectEditorValidation {
            ProjectValidator.validate(
                project, others: projectStore.projects, rootNeedsChoosing: rootNeedsChoosing,
                presence: presence,
                imageState: { projectBackgrounds.imageState(ofPath: $0) },
                captureNotes: captureNotes,
                origins: captureOrigins,
                flags: featureFlags,
                remoteGateOpen: remoteTerminalsEnabled,
                viewsReadServers: projectViewsReadServers,
                isAnotherServer: { isAnotherServer(pin: $0) })
        }
        // No error depends on a folder being there.
        let validation = validate(project, presence: { _ in .noAnswer })
        if !validation.isValid {
            let isAboutPlace = [.root, .remoteServer, .remoteFolder].contains { validation.errors[$0] != nil }
            return .failure(ProjectWriteFailure(isAboutPlace ? .unclearFolder : .other, Self.lines(validation.errors).joined(separator: "; ")))
        }
        do {
            if program == nil {
                try projectStore.upsert(project)
            } else if try !projectStore.upsert(project, replacing: stored) {
                // Merging would mix in where another Mac just made it open.
                return .failure(ProjectWriteFailure(.changedMeanwhile))
            }
        } catch let error as ProjectStoreError {
            let kind: ProjectWriteFailure.Kind = if case .duplicateName = error { .nameTaken } else { .other }
            return .failure(ProjectWriteFailure(kind, ProjectEditorViewModel.message(for: error)))
        } catch {
            return .failure("\(error.localizedDescription)")
        }
        let saved = projectStore.project(id: project.id) ?? project
        if let stored { applyProjectSave(previous: stored, saved: saved, source: sessionSource, merged: mergedSource) }
        if let sessionSource {
            linkSession(sessionSource, to: saved)
        }
        return .success(WrittenProject(
            previous: stored, saved: saved, tabsLeftOut: tabsLeftOut, tabsOutsideFolder: tabsOutsideFolder, viewsLeftOut: viewsLeftOut, asked: project,
            notes: [Self.leftOutLine(leftOutViews), keptLayoutWarning, startupCommandWarning].compactMap(\.self),
            validate: { validate(project, presence: $0) }))
    }

    private func writeProjectForXPC(_ request: ProjectWriteRequest, editing storedID: UUID?) async -> CLIOutcome<ProjectWriteReply> {
        let written: WrittenProject
        switch await writeProject(request, editing: storedID) {
        case .success(let value): written = value
        case .failure(let failure): return .failure(failure.message)
        }
        let (stored, saved) = (written.previous, written.saved)
        var appliesOnNextOpen: [String] = []
        if let stored {
            if stored.layout != saved.layout { appliesOnNextOpen.append("layout") }
            if stored.remote != saved.remote || stored.opensOn != saved.opensOn { appliesOnNextOpen.append("remote") }
        }
        // Asked after the save, which a folder never stops: only for warnings.
        let limits = ProjectValidator.folders(of: written.asked, opensRemotely: remoteTerminalsEnabled && written.asked.opensRemotely, viewsReadServers: projectViewsReadServers)
            .values.map { ($0, ProjectOpenTarget.neededFolderWait) }
        let folders = await localFolders.presence(of: Dictionary(limits, uniquingKeysWith: max))
        var warnings = Self.lines(written.validate { folders[$0] ?? .noAnswer }.warnings) + written.notes
        if request.symbolName != nil, let name = saved.customSymbolName, !ProjectSymbol.exists(name) {
            warnings.append(Self.unknownSymbolWarning(name))
        }
        let remote = projectRemotePayload(saved)
        // A request with remote fields always gets `opensOn`, so the CLI can tell
        // this app from one that predates them and dropped the fields.
        var opensOn = remote.opensOn
        if request.hasRemoteFields, featureFlags.remoteTerminals, opensOn == nil {
            opensOn = ProjectOpensOnOption.thisMac.rawValue
        }
        return .success(ProjectWriteReply(
            id: saved.id, name: saved.name, rootPath: saved.rootPath,
            paneCount: saved.layout.paneCount, tabCount: saved.layout.tabCount,
            created: stored == nil, warnings: warnings, appliesOnNextOpen: appliesOnNextOpen,
            look: projectLooksBuilder()(saved), remote: remote.remote, opensOn: opensOn,
            shared: saved.isShared))
    }

    /// Where a Project created from `session` opens with `request`'s options,
    /// so its layout is measured from there. An unusable option is ignored
    /// here; the write reports it. For a program nothing is measured from a
    /// folder on this Mac, and none is looked at: the server could choose it,
    /// and would learn the names of the user's folders when the Project opens.
    static func newProjectPlace(
        for session: SessionRuntime, request: ProjectWriteRequest, server: RemoteServerRef?, program: ProgramProjectWrite? = nil
    ) -> SaveSessionAsProject.NewProjectPlace {
        let root = program != nil ? Project.noLocalFolderPath : request.rootPath.flatMap { $0.hasPrefix("/") ? Project.standardizedRoot($0) : nil }
        let start = Project(name: "", rootPath: program != nil ? "" : root ?? SessionProjectCapture.derivedRoot(of: session.tree) ?? "")
        return SaveSessionAsProject.NewProjectPlace(
            root: root,
            remoteFolder: request.remoteRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
            part: program?.part,
            opening: { filledIn in
                var project = start
                project.remote = filledIn
                project.opensOn = filledIn == nil ? .thisMac : .remote
                project = placed(project, by: request, server: server)
                return project.opensRemotely ? project.remote : nil
            })
    }

    /// The server the Project's own Session opened on and the folder an edit
    /// measures it from, or nil for any other Session and one opened on this
    /// Mac. Its Tabs and views there survive a change of server or of Open on;
    /// the remote options only move the folder. `placed` is the Project as the
    /// edit leaves it.
    static func sessionRemote(of session: SessionRuntime, stored: Project, placed: Project, request: ProjectWriteRequest) -> ProjectRemote? {
        guard session.projectID == stored.id, var opened = session.oneOffRemote(for: stored) ?? (stored.opensRemotely ? stored.remote : nil) else { return nil }
        if request.remoteRoot != nil || request.remoteServer != nil || (request.hasRemoteFields && placed.opensRemotely),
           let folder = placed.remote?.rootPath {
            opened.rootPath = folder
        }
        return opened
    }

    /// Keeps what was changed in the Project's layout since its own Session
    /// opened, and says so. `project edit` can't ask, so it refuses when both
    /// changed the same thing, or when Batty can't tell which is newer and
    /// something would go. Another Session replaces the layout, as asked.
    private static func settleSessionLayout(_ draft: inout ProjectDraft, stored: Project, placed: Project) -> CLIOutcome<String?> {
        let captured = draft.makeProject().layout
        let hint = settleHint
        // Those of the Session's own Tabs that weren't reopened at launch.
        func heldTabsRefusal() -> CLIOutcome<String?>? {
            guard draft.lacksRestoredTabs else { return nil }
            let loss = draft.layoutLoss(from: ProjectDraft.normalized(stored))
            guard !loss.isEmpty else { return nil }
            let reason = draft.lacksHeldTabs ? "Remote Terminals was off when Batty started" : "their terminals had ended or hadn't started when Batty quit"
            return .failure("layout: some of this Session's Tabs weren't reopened, because \(reason); saving would remove \(loss.summary) from the Project, so nothing was saved. \(hint)")
        }
        if draft.sessionBaseIsUnknown {
            if let refusal = heldTabsRefusal() { return refusal }
            let loss = ProjectDraft.normalized(stored).layout.missing(from: captured)
            guard !loss.isEmpty else { return .success(nil) }
            return .failure("layout: saving would remove \(loss.summary) from the Project, and Batty can't tell whether the Project or this Session is newer, so nothing was saved. \(hint)")
        }
        guard draft.comparesWithSession else { return .success(nil) }
        // The rest of the Project isn't taken from the Session.
        let conflicts = draft.rebase(onto: placed).filter { $0.isInLayout || $0 == .layout }
        if let refusal = heldTabsRefusal() { return refusal }
        let layout = draft.makeProject().layout
        guard conflicts.isEmpty else {
            let loss = ProjectDraft.normalized(stored).layout.missing(from: layout)
            let would = loss.isEmpty ? "" : "; saving would remove \(loss.summary)"
            if draft.baseIsRearranged {
                return .failure("layout: the Panes or Tabs were changed while the Project was running, here or on another Mac, so nothing was saved\(would). \(hint)")
            }
            return .failure("layout: the Project and this Session were both changed since it was opened, so nothing was saved\(would). \(hint)")
        }
        guard !layout.isSameDefinition(as: captured) else { return .success(nil) }
        let added = layout.missing(from: captured)
        guard !added.isEmpty else { return .success("layout: kept changes made to the Project after this Session was opened") }
        let verb = added.panes.count + added.tabs.count == 1 ? "was" : "were"
        return .success("layout: kept \(added.summary) that \(verb) added to the Project after this Session was opened")
    }

    private static let settleHint = "Use Update Project in Batty, which asks, or give the layout you want with --layout"

    /// Whether the first `count` terminal Tabs, which `--startup-command` fills
    /// in order, are the caller's own: `layout` may have taken over Tabs that
    /// `captured`, the Session, doesn't have.
    private static func isSameTab(forFirst count: Int, of layout: ProjectLayout, asIn captured: ProjectLayout) -> Bool {
        if layout.keepsTabs(of: captured) { return true }
        func places(_ layout: ProjectLayout) -> [String] { layout.panes.flatMap(\.tabs).prefix(count).map(\.placeKey) }
        return places(layout) == places(captured)
    }

    private static func leftOutLine(_ views: [SessionProjectCapture.LeftOutView]) -> String? {
        guard !views.isEmpty else { return nil }
        let names = views.map { "\($0.kind.displayName) (\($0.serverName))" }.joined(separator: ", ")
        let panes = views.count == 1 ? "1 Pane that reads" : "\(views.count) Panes that read"
        return "layout: left out \(panes) a server the Project doesn't open on: \(names)"
    }

    /// `project` with the root and remote `request` gives it, which is where
    /// the captured layout will open. An invalid option is ignored here; the
    /// write reports it.
    static func placed(_ project: Project, by request: ProjectWriteRequest, server: RemoteServerRef?) -> Project {
        var placed = project
        if request.clearRoot == true { placed.rootPath = "" }
        if let root = request.rootPath, root.hasPrefix("/") { placed.rootPath = Project.standardizedRoot(root) }
        return (try? ProjectWriteBuilder.applyRemote(request, server: server, to: placed, home: NSHomeDirectory())) ?? placed
    }

    private static func lines(_ messages: [ProjectEditorField: String]) -> [String] {
        messages.map { "\($0.key.cliPath): \($0.value)" }.sorted()
    }

    /// Takes the picker's route: a Background Sets image is fetched into
    /// the Hosted folder and a My Images image found by digest, and either
    /// is copied into `importer`'s folder; a local file is imported. Any
    /// failure fails the whole write. `destination` names that folder in
    /// failure messages.
    func resolveBackgroundImages(_ references: [ProjectBackgroundReference], importer: TerminalBackgroundImageImporter, destination: String) async -> CLIOutcome<[ProjectBackgroundReference: ResolvedProjectImage]> {
        guard !references.isEmpty else { return .success([:]) }
        let images = backgroundImages
        let hosted = images.hosted
        if references.contains(where: { if case .myImage = $0 { false } else if case .file = $0 { false } else { true } }) {
            await hosted.catalogsForCLI()
        }
        if references.contains(where: { if case .myImage = $0 { true } else { false } }) {
            await images.refresh()
        }
        var hostedImages: [ProjectBackgroundReference: HostedBackgroundImage] = [:]
        for reference in references {
            let lookup: CLIOutcome<HostedBackgroundImage>
            switch reference {
            case .hostedID(let id): lookup = hosted.hostedImage(id: id)
            case .hosted(let set, let title): lookup = hosted.hostedImage(set: set, title: title)
            case .myImage, .file: continue
            }
            switch lookup {
            case .success(let image): hostedImages[reference] = image
            case .failure(let message): return .failure(message)
            }
        }
        var result: [ProjectBackgroundReference: ResolvedProjectImage] = [:]
        for reference in references {
            let copy: String?
            switch reference {
            case .hostedID, .hosted:
                guard let image = hostedImages[reference] else { continue }
                guard let path = await hosted.select(image).value else {
                    return .failure("couldn't download \"\(image.title)\"; nothing was saved")
                }
                copy = await importer.adoptImage(path: path, from: images.pickSources)
                if copy == nil { return .failure("couldn't copy \"\(image.title)\" into \(destination); nothing was saved") }
            case .myImage(let digest):
                guard let entry = images.entries.first(where: { $0.digest == digest }) else {
                    return .failure("no My Images image has the digest \"\(digest)\"; run `batty background list` to see them")
                }
                copy = await importer.adoptImage(path: entry.path, from: images.pickSources)
                if copy == nil { return .failure("couldn't copy \"\(entry.name)\" into \(destination); nothing was saved") }
            case .file(let path):
                do {
                    copy = try await importer.importImage(from: URL(fileURLWithPath: path))
                } catch {
                    return .failure("couldn't use \(path) as a background: \(error.localizedDescription); nothing was saved")
                }
            }
            guard let copy else { continue }
            result[reference] = ResolvedProjectImage(path: copy, image: tabImageIdentity.identity(forPath: copy, keeping: nil))
        }
        return .success(result)
    }
}
