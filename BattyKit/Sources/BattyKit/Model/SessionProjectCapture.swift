// SessionProjectCapture.swift

import BattyXPCCore
import Foundation

/// Which saved Tab of its Project each live Tab of a Session is.
struct SessionSavedTabs: Equatable {
    /// Live Tab id to saved Tab id. No saved id appears twice.
    var ids: [UUID: UUID] = [:]
    /// Saved Tabs known to have a terminal that no Tab in `ids` accounts for.
    var taken: Set<UUID> = []

    @MainActor
    init(_ session: SessionRuntime) {
        for tab in session.tree.allPanes.flatMap(\.tabs) {
            guard let ref = tab.projectTab, ref.projectID == session.projectID else { continue }
            claim(ref.tabID, for: tab.id)
        }
    }

    mutating func claim(_ saved: UUID, for live: UUID) {
        if ids[live] == nil, !ids.values.contains(saved) { ids[live] = saved }
    }
}

/// A live Session read into Project form: the explicit, one-shot converter
/// behind Save as Project. It reads the Session and writes nothing: no
/// Session, Pane or Tab state changes, `ProjectStore` is not touched, and it
/// never runs on quit or on a timer. The result becomes a `ProjectDraft` the
/// user reviews in the Project Editor; nothing is stored until they click Save.
///
/// Captured: the split topology (direction and nesting) and each split's
/// sizes, every Pane's kind and hidden state, the focused Pane, each Terminal
/// Pane's active Tab, each Terminal Tab's working directory relative to the
/// root, its title when the user set one and the startup command it was
/// opened with, a Git Status Pane's repository folder, and the Session's
/// color.
///
/// Not captured: startup commands are never inferred from running processes,
/// so a Tab the Project didn't open has none; automatic Tab titles (a process
/// name or folder name would freeze into a wrong label), Process Status pids,
/// scrollback, non-Terminal Panes' placeholder Tab, view Panes that read a
/// server other than the Project's own (`remote`; a Project has no per-Pane
/// source yet, and one must never come back as a local view, while a view
/// reading the Project's server reopens on it, so Update Project keeps it),
/// and the backgrounds: `SaveSessionAsProject` reads the Session's, Panes' and Tabs' overrides
/// through `paneIDs` and `tabIDs`, because it has to copy files.
struct SessionProjectCapture: Equatable {
    var layout: ProjectLayout
    /// Absolute and standardized. `NSHomeDirectory()` when the Session has no
    /// known working directory (`rootIsFallback`).
    var rootPath: String
    /// No Terminal Tab reported a working directory, so `rootPath` is only a
    /// placeholder and the editor must ask for a real root.
    var rootIsFallback: Bool
    var color: SessionColor
    /// Field messages for the editor: Tabs and repositories whose folder lies
    /// outside the root and were stored as the root instead.
    var notes: [ProjectEditorField: String]
    /// The runtime Tab behind each captured Tab, by slot, for Terminal Panes.
    var tabIDs: [Int: [UUID]] = [:]
    /// The runtime Pane behind each slot.
    var paneIDs: [Int: UUID] = [:]
    var sessionID: UUID? = nil
    /// The Project the Session belongs to. `layout` holds only the Tab ids
    /// saved in it.
    var sessionProjectID: UUID? = nil
    /// Saved Tabs that a terminal outside the Session is known to belong to,
    /// so no Tab here may take their ids by looking alike.
    var takenTabIDs: Set<UUID> = []

    /// The Session as a Save's source, once every Tab in `layout`, still laid
    /// out as captured, has its id.
    func source(for layout: ProjectLayout) -> ProjectSessionSource? {
        guard let sessionID else { return nil }
        var liveTabs: [UUID: UUID] = [:]
        for (slot, pane) in layout.panes.enumerated() {
            for (tab, live) in zip(pane.tabs, tabIDs[slot] ?? []) {
                if let id = tab.stableID { liveTabs[id] = live }
            }
        }
        return ProjectSessionSource(sessionID: sessionID, paneIDs: paneIDs, tabIDs: tabIDs, liveTabs: liveTabs)
    }

    /// `layout` as `project`, or a new Project, stores it. Only the Project
    /// the Session belongs to keeps Tab ids: a Tab with none, as in a Session
    /// restored from before Tabs had them, takes that of the saved Tab it
    /// clearly is. Every other Tab gets a new one.
    func identifiedLayout(for project: Project?) -> ProjectLayout {
        guard let project, project.id == sessionProjectID else { return layout.removingTabIDs.fillingTabIDs() }
        return layout.carryingTabIDs(from: project.layout, except: takenTabIDs).fillingTabIDs()
    }

    /// Reads the working directory a Tab is in right now, or nil when it has
    /// none that is absolute. The live value is read on purpose: this runs
    /// from a menu or button action, not from a view update.
    @MainActor
    static func workingDirectory(of tab: TabRuntime) -> String? {
        let candidates = [tab.terminal.workingDirectory, tab.workingDirectory, tab.terminal.configuration.workingDirectory]
        for candidate in candidates {
            if let candidate, candidate.hasPrefix("/") { return Project.standardizedRoot(candidate) }
        }
        return nil
    }

    /// `root` is the folder Tabs are made relative to. Nil derives it from
    /// the Session: the anchor Tab's folder (the first leaf Pane's first Tab,
    /// as auto-naming does), else the first Terminal Tab that has one, else
    /// `homeDirectory`.
    ///
    /// `savedTabs` says which saved Tab each Tab is; the default knows only
    /// what the Tabs themselves do. `AppStateStore.savedTabs(of:)` also knows
    /// their terminals.
    ///
    /// `gitDirectory` reads a Git Status Pane's folder; the default reads the
    /// live content, and tests supply their own so no real watcher starts.
    @MainActor
    static func capture(
        session: SessionRuntime,
        root requestedRoot: String? = nil,
        homeDirectory: String = NSHomeDirectory(),
        remote: ProjectRemote? = nil,
        savedTabs: SessionSavedTabs? = nil,
        gitDirectory: @MainActor (PaneRuntime) -> String? = { pane in
            if let restoring = pane.content as? RemoteViewRestoringPaneContent, case .gitStatus(let path) = restoring.restored.spec { return path }
            return (pane.content as? GitStatusPaneContent)?.directoryPath
        }
    ) -> SessionProjectCapture {
        let savedTabs = savedTabs ?? SessionSavedTabs(session)
        let tree = session.tree
        let root: String
        var rootIsFallback = false
        var homeRootNote: String?
        if let requestedRoot, requestedRoot.hasPrefix("/") {
            root = Project.standardizedRoot(requestedRoot)
        } else if let derived = derivedRoot(of: tree) {
            root = derived
            if derived == Project.standardizedRoot(homeDirectory) {
                homeRootNote = String(
                    localized: "This Session is in your home folder, which is not usually a Project root.",
                    comment: "Project Editor: Save as Project from a Session at the home folder"
                )
            }
        } else {
            root = Project.standardizedRoot(homeDirectory)
            rootIsFallback = true
        }

        var slot = 0
        var notes: [ProjectEditorField: String] = [:]
        var tabIDs: [Int: [UUID]] = [:]
        var paneIDs: [Int: UUID] = [:]
        var focusedSlot = 0
        var fractions: [[Double]] = []
        if let homeRootNote { notes[.root] = homeRootNote }

        func capturePane(_ pane: PaneRuntime) -> ProjectPane {
            defer { slot += 1 }
            paneIDs[slot] = pane.id
            if pane.id == tree.focusedPaneID { focusedSlot = slot }
            var captured = captureContent(of: pane)
            captured.isHidden = pane.isHidden
            return captured
        }

        func captureContent(of pane: PaneRuntime) -> ProjectPane {
            switch pane.kind {
            case .terminal:
                tabIDs[slot] = pane.tabs.map(\.id)
                let tabs = pane.tabs.enumerated().map { index, tab -> ProjectTab in
                    var directory = "."
                    // In a Session of a Project that opens on a server, a
                    // remote Tab's folder is relative to the server folder.
                    if let remote, tab.isRemote {
                        let cwd = tab.workingDirectory ?? tab.remote?.metadata?.workingDirectory
                        if tab.remote?.server.pin == remote.serverKeyHash, let cwd,
                           let relative = remoteRelativePath(of: cwd, in: remote.rootPath) {
                            directory = relative
                        } else {
                            notes[.tabDirectory(slot: slot, tab: index)] = String(
                                localized: "This Tab was working on another server or outside the Project's folder there, so it is set to that folder.",
                                comment: "Project Editor: a captured remote Tab whose folder is outside the Project's remote folder"
                            )
                        }
                    } else if let cwd = workingDirectory(of: tab) {
                        if let relative = relativePath(of: cwd, in: root) {
                            directory = relative
                        } else {
                            notes[.tabDirectory(slot: slot, tab: index)] = String(
                                localized: "This Tab was working outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
                                comment: "Project Editor: a captured Tab whose folder is outside the Project root"
                            )
                        }
                    }
                    let title = tab.titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ProjectTab(title: title?.isEmpty == false ? title : nil, workingDirectory: directory, startupCommand: tab.projectStartupCommand, stableID: savedTabs.ids[tab.id])
                }
                let active = pane.tabs.firstIndex { $0.id == pane.activeTabID } ?? 0
                return ProjectPane(kind: .terminal, tabs: tabs, activeTab: active)
            case .gitStatus:
                var repository: String?
                if let remote, pane.source.server != nil, let path = gitDirectory(pane) {
                    // A kept server view: its folder is on the Project's server.
                    if let relative = remoteRelativePath(of: path, in: remote.rootPath) {
                        repository = relative == "." ? nil : relative
                    } else {
                        notes[.repository(slot: slot)] = String(
                            localized: "This view was showing a repository outside the Project's folder on the server, so it is set to that folder.",
                            comment: "Project Editor: a captured server Git Status folder outside the Project's remote folder"
                        )
                    }
                } else if let path = gitDirectory(pane) {
                    let standardized = Project.standardizedRoot(path)
                    if let relative = relativePath(of: standardized, in: root) {
                        repository = relative == "." ? nil : relative
                    } else {
                        notes[.repository(slot: slot)] = String(
                            localized: "This view was showing a repository outside the root folder, so it is set to the root. Choose a folder inside the root to change it.",
                            comment: "Project Editor: a captured Git Status folder outside the Project root"
                        )
                    }
                }
                return ProjectPane(kind: .gitStatus, repositoryPath: repository)
            case .processStatus, .systemMetrics, .lmStudioDashboard:
                return ProjectPane(kind: pane.kind)
            case .logs:
                let restoring = pane.content as? RemoteViewRestoringPaneContent
                let restoredSettings: LogsStreamSettings? = if case .logs(let settings)? = restoring?.restored.spec { settings } else { nil }
                guard let settings = (pane.content as? LogsPaneContent)?.settings ?? restoredSettings else { return ProjectPane(kind: .logs) }
                return ProjectPane(
                    kind: .logs,
                    logPredicate: settings.isPredicateBlank ? nil : settings.predicate,
                    logLevel: settings.level == .default ? nil : settings.level.rawValue
                )
            case .unavailable:
                return (pane.content as? UnavailableViewPaneContent)?.storedPane ?? ProjectPane(kind: .unavailable)
            }
        }

        // A same-direction split nested in a split is one n-ary split, so
        // `(a | (b | c))` and `(a | b | c)` are the same arrangement, and the
        // second is what the presets are. Each member's size is its share of
        // the whole chain, so the sizes survive the flattening. Fractions are
        // recorded in pre-order, the order `validFractions()` reads.
        func captureNode(_ node: SplitTreeNode) -> ProjectLayoutNode {
            guard case .split(_, let direction, _, _, _) = node else {
                if case .leaf(let pane) = node { return .pane(capturePane(pane)) }
                return .pane(.terminal())
            }
            let index = fractions.count
            fractions.append([])
            var children: [ProjectLayoutNode] = []
            var shares: [Double] = []
            func collect(_ member: SplitTreeNode, share: Double) {
                if case .split(_, let memberDirection, let ratio, let left, let right) = member, memberDirection == direction {
                    collect(left, share: share * ratio.value)
                    collect(right, share: share * (1 - ratio.value))
                } else {
                    children.append(captureNode(member))
                    shares.append(share)
                }
            }
            collect(node, share: 1)
            fractions[index] = Self.rounded(shares)
            return .split(direction: direction, children: children)
        }

        var topology = Self.localLayout(of: tree.root, keeping: remote?.serverKeyHash).map(captureNode) ?? .pane(.terminal())
        // `PaneLayout.apply` builds the 2x2 grid column-major; the Project
        // preset is row-major. Reorder the slots so both read as the grid.
        if Self.shape(of: topology) == Self.columnMajorGridShape {
            let panes = topology.panes
            let order = [0, 2, 1, 3]
            topology = ProjectLayout.preset(.twoByTwoGrid).root.withPanes(order.map { panes[$0] })
            let swap = [1: 2, 2: 1]
            tabIDs = Dictionary(uniqueKeysWithValues: tabIDs.map { (swap[$0.key] ?? $0.key, $0.value) })
            paneIDs = Dictionary(uniqueKeysWithValues: paneIDs.map { (swap[$0.key] ?? $0.key, $0.value) })
            focusedSlot = swap[focusedSlot] ?? focusedSlot
            // Column-major sizes are [columns], [left rows], [right rows]. A
            // row-major grid has one row split and the same column split in
            // each row, so the left column's rows and the column split carry.
            if fractions.count == 3 {
                fractions = [fractions[1], fractions[0], fractions[0]]
            }
            notes = Dictionary(uniqueKeysWithValues: notes.map { field, note in
                switch field {
                case .tabDirectory(let slot, let tab): (.tabDirectory(slot: swap[slot] ?? slot, tab: tab), note)
                case .repository(let slot): (.repository(slot: swap[slot] ?? slot), note)
                default: (field, note)
                }
            })
        }
        return SessionProjectCapture(
            layout: ProjectLayout(
                root: topology,
                preset: matchingPreset(for: topology),
                focusedSlot: focusedSlot,
                splitFractions: fractions.isEmpty ? nil : fractions
            ),
            rootPath: root,
            rootIsFallback: rootIsFallback,
            color: session.sessionColor,
            notes: notes,
            tabIDs: tabIDs,
            paneIDs: paneIDs,
            sessionID: session.id,
            sessionProjectID: session.projectID,
            takenTabIDs: savedTabs.taken
        )
    }

    /// `root` without the view Panes that read a server, except those reading
    /// the server whose pin is `keptPin`, or nil when none is left (the
    /// Project then gets one plain Terminal Pane).
    @MainActor
    private static func localLayout(of root: SplitTreeNode, keeping keptPin: String?) -> SplitTreeNode? {
        let remote = root.allLeafPanes.filter { pane in
            guard pane.kind != .terminal, let server = pane.source.server else { return false }
            return keptPin == nil || server.pin != keptPin
        }
        var pruned: SplitTreeNode? = root
        for pane in remote {
            pruned = pruned.flatMap { SplitTreeNode.removingPane(pane.id, from: $0) }
        }
        return pruned
    }

    /// Four decimals, with the last entry taking the rounding so each list
    /// sums to 1.
    static func rounded(_ shares: [Double]) -> [Double] {
        func round4(_ value: Double) -> Double { (value * 10_000).rounded() / 10_000 }
        var result = shares.dropLast().map(round4)
        result.append(round4(1 - result.reduce(0, +)))
        return result
    }

    @MainActor
    private static func derivedRoot(of tree: SplitTree) -> String? {
        let anchor = tree.root.firstLeafPane
        if anchor.kind == .terminal, let first = anchor.tabs.first, let cwd = workingDirectory(of: first) {
            return cwd
        }
        for pane in tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs {
                if let cwd = workingDirectory(of: tab) { return cwd }
            }
        }
        return nil
    }

    /// The preset whose split structure equals `topology`'s, comparing only
    /// direction and nesting. Nil is the editor's Custom thumbnail.
    static func matchingPreset(for topology: ProjectLayoutNode) -> PaneLayout? {
        let shape = Self.shape(of: topology)
        return PaneLayout.allCases.first { preset in
            ProjectLayout.preset(preset).root == shape
        }
    }

    private static func shape(of topology: ProjectLayoutNode) -> ProjectLayoutNode {
        topology.mappingPanes { _, _ in .terminal() }
    }

    private static let columnMajorGridShape = ProjectLayoutNode.split(direction: .horizontal, children: [
        .split(direction: .vertical, children: [.pane(.terminal()), .pane(.terminal())]),
        .split(direction: .vertical, children: [.pane(.terminal()), .pane(.terminal())]),
    ])

    /// `path` relative to `root`, "." for the root itself, or nil when it lies
    /// outside. Compared lexically first; if that fails, again with symlinks
    /// resolved on both sides (`/tmp` and `/private/tmp` name one folder).
    static func relativePath(of path: String, in root: String) -> String? {
        let candidate = Project.standardizedRoot(path)
        let base = Project.standardizedRoot(root)
        guard candidate.hasPrefix("/"), base.hasPrefix("/") else { return nil }
        if let relative = lexicalRelativePath(candidate, in: base) { return relative }
        let resolvedCandidate = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
        let resolvedBase = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
        return lexicalRelativePath(resolvedCandidate, in: resolvedBase)
    }

    /// `path` relative to a folder on a server, lexically. A `~/…` root
    /// also matches an absolute path under a `/Users/<name>` or
    /// `/home/<name>` home, since a server reports absolute folders.
    static func remoteRelativePath(of path: String, in root: String) -> String? {
        func standardized(_ value: String) -> String {
            guard value == "~" || value.hasPrefix("~/") else { return Project.standardizedRoot(value) }
            let rest = Project.standardizedRoot("/" + value.dropFirst())
            return rest == "/" ? "~" : "~" + rest
        }
        let base = standardized(root)
        let candidate = standardized(path)
        if let relative = lexicalRelativePath(candidate, in: base) { return relative }
        guard base.hasPrefix("~"), candidate.hasPrefix("/") else { return nil }
        let parts = candidate.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Users" || parts[0] == "home" else { return nil }
        let rest = parts.dropFirst(2).joined(separator: "/")
        return lexicalRelativePath(rest.isEmpty ? "~" : "~/" + rest, in: base)
    }

    private static func lexicalRelativePath(_ path: String, in root: String) -> String? {
        if path == root { return "." }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    // MARK: - Draft building

    /// The Session title unless it is still the default "Session N", else the
    /// root's `ProjectNameResolver` name or folder name. `nameForRoot` is
    /// injected because the resolver reads the filesystem.
    @MainActor
    static func suggestedName(
        session: SessionRuntime,
        capture: SessionProjectCapture,
        nameForRoot: @MainActor (String) -> String? = ProjectEditorViewModel.suggestedName(forRoot:)
    ) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, !AppStateStore.isDefaultSessionTitle(title) { return title }
        if !capture.rootIsFallback, let name = nameForRoot(capture.rootPath), !name.isEmpty { return name }
        return ProjectEditorViewModel.untitledName
    }

    /// `base`, or "base 2", "base 3", ... when another Project already has
    /// the name (names are unique ignoring case).
    static func uniqueName(_ base: String, among existing: [String]) -> String {
        let taken = Set(existing.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var counter = 2
        while taken.contains("\(base) \(counter)".lowercased()) { counter += 1 }
        return "\(base) \(counter)"
    }

    /// A new, unsaved Project. The run toggle starts on, as for New Project...:
    /// it only matters once the user adds a command, and the trust sheet
    /// prompts before anything runs.
    func newDraft(name: String, existingNames: [String]) -> ProjectDraft {
        var draft = ProjectDraft(
            name: Self.uniqueName(name, among: existingNames),
            rootPath: rootPath,
            color: color,
            layout: identifiedLayout(for: nil)
        )
        draft.captureNotes = notes
        draft.rootNeedsChoosing = rootIsFallback
        return draft
    }

    /// The stored Project with its layout replaced whole by this capture.
    /// Name, root, symbol, color, the run toggle, the approval, sharing and
    /// the shared image carry over; `SaveSessionAsProject` fills in the rest
    /// of the Session's state. This capture must have been made against
    /// `project.rootPath`.
    func updateDraft(of project: Project) -> ProjectDraft {
        var draft = ProjectDraft(project: project)
        draft.layout = identifiedLayout(for: project)
        draft.captureNotes = notes
        return draft
    }
}
