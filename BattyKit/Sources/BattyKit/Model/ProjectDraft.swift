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
    /// The captured Session's view Panes that `layout` leaves out. The CLI
    /// reports them; the editor doesn't. Not part of the Project.
    var leftOutViews: [SessionProjectCapture.LeftOutView] = []
    /// The live Session this draft was captured from, which a Save links to
    /// the stored Project. Not part of the Project.
    var sessionSource: ProjectSessionSource?
    /// The root is a placeholder because the captured Session had no known
    /// folder; the editor reports it as an error until the user sets one.
    var rootNeedsChoosing = false
    /// The stored Project this draft was made from, normalized; nil for one
    /// that isn't stored. It stays with a draft that waits behind the
    /// unsaved-changes question. Not part of the Project.
    private(set) var base: Project?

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
                case .processStatus, .systemMetrics, .lmStudioDashboard:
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

    /// Takes from `stored` every group this draft left as it was in `base`, and
    /// makes `stored` the new base. Returns the groups both sides changed
    /// differently, which keep the draft's value. Text the user is typing
    /// stays as typed unless its stored value changed.
    mutating func rebase(onto stored: Project) -> Set<ProjectRebaseGroup> {
        guard let base else { return [] }
        let target = Self.normalized(stored)
        let own = makeProject()
        let (new, conflicts) = own.rebased(from: base, onto: target)
        self.base = target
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

    /// Takes `groups` as they are stored, giving up this draft's values.
    mutating func takeStored(_ groups: Set<ProjectRebaseGroup>) {
        guard let base else { return }
        let own = makeProject()
        take(own.taking(groups, from: base), over: own)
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
    }

    /// `own` is this draft's layout, normalized.
    private mutating func takeLayout(_ new: ProjectLayout, over own: ProjectLayout) {
        guard new != own else { return }
        guard new.keepsTabs(of: own) else {
            // These Tabs may no longer be the captured Session's.
            layout = new
            sessionSource = nil
            captureNotes = [:]
            captureOrigins = CaptureOrigins()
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
        for field in settled { captureNotes[field] = nil }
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
    /// The Project Editor removed a Tab, changed a Pane's kind or changed the
    /// preset, so equal counts no longer mean the same Tabs.
    var layoutRestructured = false
}
