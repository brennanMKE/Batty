// ProjectDraft.swift

import BattyXPCCore
import Foundation

/// The Project Editor's working copy. Free-form text is kept as typed
/// (blank titles, a `~` in the root, surrounding whitespace); `makeProject()`
/// is the single place it is normalized into a storable `Project`, and the
/// editor's dirty check compares normalized forms so typing a space and
/// deleting it is not a change.
struct ProjectDraft: Equatable {
    var id: UUID
    var name: String
    var rootPath: String
    var color: SessionColor
    /// `#RRGGBB` for a color outside the palette; `color` then holds the
    /// nearest palette entry.
    var customColorHex: String?
    var symbol: ProjectSymbol
    /// An SF Symbol outside the legacy set; `symbol` is then `.folder`.
    var customSymbolName: String?
    var layout: ProjectLayout
    var runStartupCommandsOnOpen: Bool
    /// Carried through untouched: editing commands never clears it, so
    /// reverting to the approved commands does not prompt again (#0473
    /// compares hashes at open time).
    var approvedCommandsHash: String?
    var approvedHereHash: String?
    var lastOpenedAt: Date?
    /// Edited by the Sharing checkbox, and part of dirty tracking and Save.
    var isShared = false
    /// Carried through untouched; the store stamps it on save.
    var modifiedAt: Date?
    /// `nil` follows Settings. Edited by the Background row's sheet.
    var background: TerminalBackgroundSettings?
    /// Carried through; the store works out what a Save publishes.
    var sharedImage: ProjectSharedImage?
    /// Carried through; the store sets it on save.
    private(set) var sharedName: String?
    /// `nil` follows Settings. Edited by the Theme row's sheet.
    var theme: ThemePair?
    /// Carried through; captured by Update Project, not edited here.
    var notificationsMuted = false
    var paneListExpanded = false
    /// Edited by the Server row; nil opens on this Mac only.
    var remote: ProjectRemote?
    var opensOn: ProjectOpensOn = .thisMac
    /// Messages about parts of a captured Session that could not be kept as
    /// they were (a folder outside the root), shown as warnings until the
    /// field or the structure around it is edited. Not part of the Project.
    var captureNotes: [ProjectEditorField: String] = [:]
    /// Where the captured Session's Tabs and views were. With it the notes for
    /// reset folders are worded for where the Project opens now, and what
    /// opens elsewhere is counted. Not part of the Project.
    var captureOrigins = CaptureOrigins()
    /// The real folders of the captured Tabs and Git Status Panes. Not part of
    /// the Project, and never part of a message.
    var capturedFolders = CapturedFolders()
    /// The captured Session's view Panes that `layout` leaves out. The CLI
    /// reports them; the editor doesn't. Not part of the Project.
    var leftOutViews: [SessionProjectCapture.LeftOutView] = []
    /// The live Session this draft was captured from, which a Save links to
    /// the stored Project. Not part of the Project.
    var sessionSource: ProjectSessionSource?
    /// The `sessionSource` this draft had before it took the stored
    /// arrangement. Its Tabs are no longer the Session's, but what the Session
    /// showed is in it, so a Save still settles what the Session is compared
    /// with. Not part of the Project.
    private(set) var mergedSource: ProjectSessionSource?
    /// The root is a placeholder because the captured Session had no known
    /// folder; the editor reports it as an error until the user sets one.
    var rootNeedsChoosing = false
    /// The stored Project this draft was made from, normalized; nil for one
    /// that isn't stored. It stays with a draft that waits behind the
    /// unsaved-changes question. Not part of the Project.
    private(set) var base: Project?
    /// `base` came from the captured Session, which may be older than the
    /// stored Project. Not part of the Project.
    private(set) var comparesWithSession = false
    /// What the captured Session was compared with, before any rebase.
    private var sessionBase: Project?
    /// The captured Session is one of the stored Project's, but nothing says
    /// which version of it. Not part of the Project.
    private(set) var sessionBaseIsUnknown = false
    /// Some of the captured Session's Tabs or views weren't reopened, because
    /// Remote Terminals was off when Batty started. Without them its layout
    /// says nothing about them. Not part of the Project.
    var lacksHeldTabs = false
    /// Some of the captured Session's Tabs had nothing to come back to when
    /// Batty quit (`SessionRuntime.lacksUnsavedTabs`). Not part of the Project.
    var lacksUnsavedTabs = false
    /// The Panes or Tabs of the running Project that the captured Session shows were changed, and not
    /// in that Session (`SessionRuntime.baseIsRearranged`). Not part of the Project.
    var baseIsRearranged = false
    /// The captured Session's Tabs without a known place in the Project, when
    /// it shows one that runs on a server. Not part of the Project.
    var unplacedRunTabs: UnplacedRunTabs?
    /// Captured and not shown yet, so nothing in it is an edit.
    private var isFreshCapture = false

    /// `project` must be the Project as stored, unchanged. Only what is changed
    /// on the draft after this wins over a later stored value.
    init(stored project: Project) {
        id = project.id
        name = project.name
        rootPath = project.rootPath
        color = project.color
        customColorHex = project.customColorHex
        symbol = project.symbol
        customSymbolName = project.customSymbolName
        layout = project.layout
        runStartupCommandsOnOpen = project.runStartupCommandsOnOpen
        approvedCommandsHash = project.approvedCommandsHash
        approvedHereHash = project.approvedHereHash
        lastOpenedAt = project.lastOpenedAt
        isShared = project.isShared
        modifiedAt = project.modifiedAt
        background = project.background
        sharedImage = project.sharedImage
        sharedName = project.sharedName
        theme = project.theme
        notificationsMuted = project.notificationsMuted
        paneListExpanded = project.paneListExpanded
        remote = project.remote
        opensOn = project.opensOn
        base = makeProject()
    }

    /// `project` as `makeProject()` would store it.
    static func normalized(_ project: Project) -> Project { ProjectDraft(stored: project).makeProject() }

    init(
        id: UUID = UUID(),
        name: String,
        rootPath: String,
        color: SessionColor,
        symbol: ProjectSymbol = .folder,
        layout: ProjectLayout = .preset(.singlePane),
        runStartupCommandsOnOpen: Bool = true,
        customColorHex: String? = nil,
        customSymbolName: String? = nil,
        background: TerminalBackgroundSettings? = nil,
        theme: ThemePair? = nil
    ) {
        self.background = background
        self.theme = theme
        self.customColorHex = customColorHex
        self.customSymbolName = customSymbolName
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.color = color
        self.symbol = symbol
        self.layout = layout
        self.runStartupCommandsOnOpen = runStartupCommandsOnOpen
        self.approvedCommandsHash = nil
        self.approvedHereHash = nil
        self.lastOpenedAt = nil
    }

    /// True when the draft holds a startup command that would be stored but
    /// the run toggle is off. Counts commands as `makeProject()` stores them.
    var showsCommandsOffHint: Bool {
        !runStartupCommandsOnOpen && !makeProject().startupCommands.isEmpty
    }

    /// For a draft with a server, which needs no folder on this Mac: the
    /// placeholder must never be saved as if it had been chosen.
    mutating func dropPlaceholderRoot() {
        guard rootNeedsChoosing else { return }
        rootPath = ""
        rootNeedsChoosing = false
    }

    /// `~` expanded and the path standardized. Empty stays empty.
    static func normalizedRoot(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return Project.standardizedRoot((trimmed as NSString).expandingTildeInPath)
    }

    private static func trimmedOrNil(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalizedRelativePath(_ text: String?) -> String {
        trimmedOrNil(text) ?? "."
    }

    /// Terminal Panes keep their Tabs and no repository; Git Status keeps a
    /// repository and no Tabs; the other kinds keep neither. Tabs on a
    /// non-Terminal Pane would otherwise reach `Project.startupCommands` and
    /// the trust hash.
    func makeProject() -> Project {
        var normalizedLayout = layout
        normalizedLayout.root = layout.root.mappingPanes { _, pane in
                var normalized = pane
                switch pane.kind {
                case .terminal:
                    let tabs = pane.tabs.map {
                        ProjectTab(
                            title: Self.trimmedOrNil($0.title),
                            workingDirectory: Self.normalizedRelativePath($0.workingDirectory),
                            startupCommand: Self.trimmedOrNil($0.startupCommand),
                            background: $0.background,
                            image: $0.image
                        )
                    }
                    normalized.tabs = tabs.isEmpty ? [ProjectTab()] : tabs
                    normalized.repositoryPath = nil
                    if normalized.background == nil { normalized.image = nil }
                case .gitStatus:
                    normalized.tabs = []
                    let path = Self.normalizedRelativePath(pane.repositoryPath)
                    normalized.repositoryPath = path == "." ? nil : path
                    normalized.clearTerminalOnlyFields()
                case .logs:
                    normalized.tabs = []
                    normalized.repositoryPath = nil
                    normalized.clearTerminalOnlyFields()
                    let predicate = pane.logPredicate ?? ""
                    normalized.logPredicate = predicate.allSatisfy(\.isWhitespace) ? nil : predicate
                case .processStatus, .systemMetrics, .lmStudioDashboard, .storage:
                    normalized.tabs = []
                    normalized.repositoryPath = nil
                    normalized.clearTerminalOnlyFields()
                case .unavailable:
                    break
                }
                return normalized
            }
        return Project(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            rootPath: Self.normalizedRoot(rootPath),
            color: color,
            symbol: symbol,
            layout: normalizedLayout,
            runStartupCommandsOnOpen: runStartupCommandsOnOpen,
            approvedCommandsHash: approvedCommandsHash,
            approvedHereHash: approvedHereHash,
            lastOpenedAt: lastOpenedAt,
            isShared: isShared,
            modifiedAt: modifiedAt,
            customColorHex: customColorHex,
            customSymbolName: customSymbolName,
            background: background,
            sharedImage: sharedImage,
            theme: theme?.normalized,
            notificationsMuted: notificationsMuted,
            paneListExpanded: paneListExpanded,
            remote: normalizedRemote,
            opensOn: opensOn,
            sharedName: sharedName
        )
    }

    /// For an Update: compares this draft with what its Session was opened with
    /// or last saved from, instead of with `stored`, the Project as it is now.
    /// The draft itself stays as captured until it is rebased. A nil
    /// `sessionBase` isn't known.
    mutating func compareWithSession(base sessionBase: Project?, stored: Project) {
        guard let sessionBase else {
            sessionBaseIsUnknown = true
            return
        }
        let target = Self.normalized(stored)
        var older = Self.normalized(sessionBase)
        // The Session shows a color outside the palette as the nearest one in it.
        if customColorHex == nil, color == older.color, color != target.color { customColorHex = older.customColorHex }
        if background == older.background, background != target.background { sharedImage = older.sharedImage }
        let own = makeProject()
        // What the Session already shows as stored was applied to it.
        older.layout = older.layoutMeasured(like: own, where: target.layout)
        for group in ProjectRebaseGroup.outsideLayout where !own.taking([group], from: target).isDifferent(from: own) {
            older = older.taking([group], from: target)
            if group == .name { older.sharedName = target.sharedName }
        }
        older.layout = older.layout.takingGivenCommands(of: own.layout, from: target.layout)
        older.id = target.id
        older.approvedCommandsHash = target.approvedCommandsHash
        older.approvedHereHash = target.approvedHereHash
        older.lastOpenedAt = target.lastOpenedAt
        older.modifiedAt = target.modifiedAt
        base = older
        self.sessionBase = older
        comparesWithSession = true
        isFreshCapture = true
    }

    /// Whether a Pane or Tab that `layoutLoss(from:)` finds may be one the user
    /// didn't remove, so a save has to ask.
    var asksAboutLayoutLoss: Bool { sessionBaseIsUnknown || lacksRestoredTabs }

    /// The Session lacks Tabs since a relaunch, for one reason or the other.
    var lacksRestoredTabs: Bool { lacksHeldTabs || lacksUnsavedTabs }

    /// The Panes and Tabs of `stored` that a save of this draft would remove.
    /// After a relaunch without some Tabs, one that the user opened since isn't taken
    /// for a stored one with another name and folder.
    func layoutLoss(from stored: Project) -> ProjectLayoutLoss {
        let own = makeProject().layout
        let loss = stored.layout.missing(from: own)
        return lacksRestoredTabs && loss.isEmpty ? stored.layout.missing(from: own, matchingNamesOnly: true) : loss
    }

    /// Takes only the layout of `captured`, an Update draft of the same Project,
    /// and compares only that with its Session. `older` is what the rest of the
    /// Session is still compared with after a save.
    mutating func takeLayout(ofCaptured captured: ProjectDraft, older: Project) {
        layout = captured.layout
        sessionSource = captured.sessionSource?.savingOnlyLayout(older: older)
        captureNotes = captured.captureNotes
        captureNotes[.background] = nil
        captureOrigins = captured.captureOrigins
        capturedFolders = captured.capturedFolders
        leftOutViews = captured.leftOutViews
        sessionBaseIsUnknown = captured.sessionBaseIsUnknown
        lacksHeldTabs = captured.lacksHeldTabs
        lacksUnsavedTabs = captured.lacksUnsavedTabs
        baseIsRearranged = captured.baseIsRearranged
        unplacedRunTabs = captured.unplacedRunTabs
        guard captured.comparesWithSession, let layout = captured.base?.layout else { return }
        base?.layout = layout
        sessionBase = base
        comparesWithSession = true
        isFreshCapture = true
    }

    /// The user sees the draft now, so what changes from here on is an edit.
    mutating func captureWasShown() {
        if isFreshCapture { isFreshCapture = false }
    }

    /// `own`, this draft or an earlier state of it, rebased on `target`.
    private func rebasing(_ own: Project, from base: Project, onto target: Project) -> (project: Project, conflicts: Set<ProjectRebaseGroup>) {
        guard comparesWithSession, sessionSource != nil else { return own.rebased(from: base, onto: target) }
        let compared = own.withoutCaptureNoise(notes: Set(captureNotes.keys), isFresh: isFreshCapture, base: base, stored: target)
        var result = compared.rebased(from: base, onto: target)
        // What wasn't changed in the Session is in `base` too, so nothing else would find it.
        let asksWhichLayout = baseIsRearranged && !own.layout.isSameDefinition(as: target.layout)
        if isFreshCapture, asksWhichLayout || unplacedRunTabs?.mayMispair(compared.layout, base: base.layout, stored: target.layout) == true {
            result.conflicts = result.conflicts.filter { !$0.isInLayout }.union([.layout])
        }
        // What is kept in a conflict is what was captured, not what it was
        // compared as.
        if result.conflicts.contains(.layout) {
            let kept = isFreshCapture && asksWhichLayout ? own.layout.takingMissingCommands(from: target.layout) : own.layout
            result.project.layout = kept.takingKnownImagePaths(from: target.layout)
            return result
        }
        let captured = own.layout.panes
        result.project.layout.root = result.project.layout.root.mappingPanes { slot, pane in
            var pane = pane
            for index in pane.tabs.indices where result.conflicts.contains(.tabFolderAndCommand(slot: slot, tab: index)) {
                pane.tabs[index].workingDirectory = captured[slot].tabs[index].workingDirectory
                pane.tabs[index].startupCommand = captured[slot].tabs[index].startupCommand
            }
            return pane
        }
        return result
    }

    /// `baseline`, what the editor loaded, as this draft would be rebased.
    func rebasingBaseline(_ baseline: Project, onto stored: Project) -> Project {
        guard let base else { return baseline }
        return rebasing(baseline, from: base, onto: Self.normalized(stored)).project
    }

    /// Takes from `stored` every group this draft left as it was in `base`, and
    /// makes `stored` the new base. Returns the groups both sides changed
    /// differently, which keep the draft's value. Text the user is typing
    /// stays as typed unless its stored value changed.
    mutating func rebase(onto stored: Project) -> Set<ProjectRebaseGroup> {
        guard let base else { return [] }
        let target = Self.normalized(stored)
        let own = makeProject()
        let (new, conflicts) = rebasing(own, from: base, onto: target)
        self.base = target
        isFreshCapture = false
        // A folder the Session left alone goes with the root it is stored with.
        if own.layout.hasCertainlySameTabs(as: base.layout) {
            capturedFolders.release { field, place in
                (place == .thisMac ? new.rootPath != own.rootPath : new.remote != own.remote)
                    && own.layout.folder(at: field) == base.layout.folder(at: field)
            }
        }
        take(new, over: own)
        return conflicts
    }

    /// `rebase(onto:)`, where `conflicts` are the ones found so far: they follow
    /// their Tabs, and the new ones are added.
    mutating func rebase(onto stored: Project, conflicts: inout Set<ProjectRebaseGroup>) {
        let before = makeProject().layout
        let found = rebase(onto: stored)
        let all = conflicts.following(before, to: makeProject().layout).union(found)
        if all != conflicts { conflicts = all }
    }

    /// Those of `conflicts` that are still ones: not what the user has settled
    /// by editing.
    func open(_ conflicts: Set<ProjectRebaseGroup>) -> Set<ProjectRebaseGroup> {
        guard !conflicts.isEmpty, let base else { return [] }
        return makeProject().groups(conflicts, stillDifferingFrom: base)
    }

    /// Takes `groups` as they are stored, giving up this draft's values. The
    /// captured Session still has its own, so in those it stays compared with
    /// what it was, and the next Update asks again.
    mutating func takeStored(_ groups: Set<ProjectRebaseGroup>) {
        guard let base else { return }
        let own = makeProject()
        if let captured = sessionSource?.captured {
            let again = comparingAgain(captured, in: groups, shown: own.layout)
            sessionSource?.captured = again
        }
        if let captured = mergedSource?.captured {
            let again = comparingAgain(captured, in: groups, shown: own.layout)
            mergedSource?.captured = again
        }
        if groups.contains(.layout) { sessionSource?.tookStoredLayout = true }
        take(own.taking(groups, from: base), over: own)
    }

    /// `captured` with `groups` as the Session was compared before; nil when
    /// that isn't known. `groups` name places in `shown`. Unless those are
    /// certainly the same Tabs in all three, the whole layout is taken.
    private func comparingAgain(_ captured: Project, in groups: Set<ProjectRebaseGroup>, shown: ProjectLayout) -> Project? {
        guard let sessionBase else { return nil }
        let placesHold = shown.hasCertainlySameTabs(as: captured.layout) && captured.layout.hasCertainlySameTabs(as: sessionBase.layout)
        return captured.taking(placesHold ? groups : Set(groups.map { $0.isInLayout ? .layout : $0 }), from: sessionBase)
    }

    /// `own` is this draft, normalized. Writes only what differs in `new`.
    private mutating func take(_ new: Project, over own: Project) {
        if new.name != own.name { name = new.name }
        if new.rootPath != own.rootPath {
            rootPath = new.rootPath
            rootNeedsChoosing = false
        }
        color = new.color
        customColorHex = new.customColorHex
        symbol = new.symbol
        customSymbolName = new.customSymbolName
        if new.theme != own.theme { theme = new.theme }
        if new.remote != own.remote {
            remote = new.remote
            captureNotes[.remoteServer] = nil
        }
        if new.opensOn != own.opensOn { opensOn = new.opensOn }
        if new.background != own.background {
            background = new.background
            captureNotes[.background] = nil
        }
        sharedImage = new.sharedImage
        isShared = new.isShared
        runStartupCommandsOnOpen = new.runStartupCommandsOnOpen
        notificationsMuted = new.notificationsMuted
        paneListExpanded = new.paneListExpanded
        approvedCommandsHash = new.approvedCommandsHash
        approvedHereHash = new.approvedHereHash
        lastOpenedAt = new.lastOpenedAt
        modifiedAt = new.modifiedAt
        sharedName = new.sharedName
        takeLayout(new.layout, over: own.layout)
        if new.rootPath != own.rootPath { measureFoldersFromRoot() }
        if new.remote != own.remote { measureFoldersFromRemote() }
    }

    // MARK: - Captured folders

    /// Measures the captured folders on this Mac again, from the draft's root.
    /// Does nothing until that is a whole path or, with no folder here, the
    /// Remote folder is one on this Mac. `localRoots` nil keeps the other
    /// folders they were measured from.
    mutating func measureFoldersFromRoot(localRoots: [String]? = nil) {
        guard !capturedFolders.isEmpty, !rootNeedsChoosing else { return }
        var root = Self.normalizedRoot(rootPath)
        if root.isEmpty, let localRoots, localRoots.contains(where: { $0 != Project.noLocalFolderPath }) { root = Project.noLocalFolderPath }
        guard root.hasPrefix("/") else { return }
        apply(capturedFolders.measure(fromRoot: root, localRoots: localRoots))
    }

    /// The same for those on the draft's server, from its Remote folder.
    mutating func measureFoldersFromRemote() {
        guard !capturedFolders.isEmpty, let remote = normalizedRemote, ProjectValidator.isRemoteFolderShape(remote.rootPath) else { return }
        let changes = capturedFolders.measure(fromFolder: remote.rootPath, onServer: remote.serverKeyHash)
        if captureOrigins != CaptureOrigins() { captureOrigins.measuredFor = remote }
        apply(changes)
    }

    /// Measures the folders that waited for the disk again.
    mutating func measureFolders(with links: FolderLinks) {
        let changes = capturedFolders.measure(with: links)
        apply(changes)
    }

    /// Writes each folder that still has the value of the last measuring, and
    /// sets or removes its note.
    mutating func apply(_ changes: [CapturedFolders.Change]) {
        let opensIn = CaptureOrigins.Place(opensOn == .remote ? normalizedRemote : nil)
        for change in changes {
            let folder = change.folder
            // What the Session is compared with after a save has to be measured
            // like the Project that is saved.
            if sessionSource?.captured?.layout.folder(at: folder.capturedField) == change.before {
                sessionSource?.captured?.layout.setFolder(folder.value, at: folder.capturedField)
            }
            if mergedSource?.captured?.layout.folder(at: folder.capturedField) == change.before {
                mergedSource?.captured?.layout.setFolder(folder.value, at: folder.capturedField)
            }
            guard let field = folder.field, layout.folder(at: field) == change.before else { continue }
            if change.before != folder.value { layout.setFolder(folder.value, at: field) }
            let isServer = folder.place != .thisMac
            let isUnanswered = folder.state == .noAnswer || (folder.state == .notAsked && folder.saved != nil)
            if isUnanswered { captureOrigins.unanswered.insert(field) } else { captureOrigins.unanswered.remove(field) }
            // One that nobody has asked about counts as outside until it answers.
            captureNotes[field] = if folder.state.path != nil {
                nil
            } else if isUnanswered {
                CaptureText.unanswered(field, keepsSaved: folder.saved != nil)
            } else if case .repository = field {
                CaptureText.resetView(from: folder.place, to: opensIn, isMeasured: isServer, projectPin: remote?.serverKeyHash)
            } else {
                CaptureText.resetTab(from: folder.place, to: opensIn, isMeasured: isServer)
            }
        }
    }

    /// `own` is this draft's layout, normalized.
    private mutating func takeLayout(_ new: ProjectLayout, over own: ProjectLayout) {
        guard new != own else { return }
        guard new.keepsTabs(of: own) else {
            // These Tabs may no longer be the captured Session's.
            layout = new
            if let sessionSource { mergedSource = sessionSource }
            sessionSource = nil
            captureNotes = [:]
            captureOrigins = CaptureOrigins()
            capturedFolders.releaseAll()
            leftOutViews = []
            return
        }
        var settled: [ProjectEditorField] = []
        let (ownPanes, newPanes) = (own.panes, new.panes)
        layout.splitFractions = new.splitFractions
        layout.focusedSlot = new.focusedSlot
        layout.preset = new.preset
        layout.root = layout.root.mappingPanes { slot, pane in
            let (was, now) = (ownPanes[slot], newPanes[slot])
            guard was != now else { return pane }
            guard pane.tabs.count == now.tabs.count else { return now }
            var edited = pane
            edited.isHidden = now.isHidden
            edited.activeTab = now.activeTab
            edited.unrecognized = now.unrecognized
            if was.repositoryPath != now.repositoryPath {
                edited.repositoryPath = now.repositoryPath
                settled.append(.repository(slot: slot))
            }
            if was.logPredicate != now.logPredicate { edited.logPredicate = now.logPredicate }
            if was.logLevel != now.logLevel { edited.logLevel = now.logLevel }
            if was.background != now.background || was.image != now.image {
                edited.background = now.background
                edited.image = now.image
                settled.append(.paneBackground(slot: slot))
            }
            for index in now.tabs.indices {
                let (oldTab, newTab) = (was.tabs[index], now.tabs[index])
                if oldTab.title != newTab.title { edited.tabs[index].title = newTab.title }
                if oldTab.workingDirectory != newTab.workingDirectory {
                    edited.tabs[index].workingDirectory = newTab.workingDirectory
                    settled.append(.tabDirectory(slot: slot, tab: index))
                }
                if oldTab.startupCommand != newTab.startupCommand { edited.tabs[index].startupCommand = newTab.startupCommand }
                if oldTab.background != newTab.background || oldTab.image != newTab.image {
                    edited.tabs[index].background = newTab.background
                    edited.tabs[index].image = newTab.image
                    settled.append(.tabBackground(slot: slot, tab: index))
                }
            }
            return edited
        }
        for field in settled {
            captureNotes[field] = nil
            capturedFolders.release(field)
        }
    }

    /// The server's pin empty means no remote; the folder is trimmed and
    /// otherwise kept as typed, since it names a path on the server.
    private var normalizedRemote: ProjectRemote? {
        guard var remote, !remote.serverKeyHash.isEmpty else { return nil }
        remote.rootPath = remote.rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return remote
    }
}

private extension ProjectPane {
    mutating func clearTerminalOnlyFields() {
        background = nil
        image = nil
        activeTab = nil
    }
}

/// The live Session a Save Session as Project draft was captured from, and
/// the runtime Pane and Tab behind each slot. Not part of the Project.
struct ProjectSessionSource: Equatable {
    let sessionID: UUID
    let paneIDs: [Int: UUID]
    let tabIDs: [Int: [UUID]]
    /// The Project as captured, before anything stored or typed was added to
    /// it. After a save it is what the Session is compared with
    /// (`SessionProjectBase`), so a Tab added in the editor isn't one that the
    /// Session has closed. Never leaves this Mac.
    var captured: Project?
    /// The Project Editor removed a Tab, changed a Pane's kind or changed the
    /// preset, so equal counts no longer mean the same Tabs.
    var layoutRestructured = false
    /// The user took the stored layout instead of the Session's, which then
    /// still lacks what it lacked.
    var tookStoredLayout = false

    /// For a save that takes only the Session's layout: the rest of the Session
    /// is still compared with `older`.
    func savingOnlyLayout(older: Project) -> ProjectSessionSource {
        guard let captured else { return self }
        var source = self
        source.captured = older
        source.captured?.layout = captured.layout
        return source
    }
}
