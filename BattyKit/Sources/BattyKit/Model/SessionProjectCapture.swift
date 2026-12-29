// SessionProjectCapture.swift

import BattyXPCCore
import Foundation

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
/// server other than the one the Project opens on (`remote`) or the one the
/// Session opened on (`sessionRemote`); a Project has no per-Pane source yet,
/// and one must never come back as a local view, a remote Tab's folder with
/// neither server to measure it from: it is never compared with the root here,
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
    /// outside the root and were stored as the root instead, and remote Tabs
    /// with no folder in a Project that opens on this Mac.
    var notes: [ProjectEditorField: String]
    /// A view Pane that is not in `layout` because it reads a server the
    /// Project doesn't open on.
    struct LeftOutView: Equatable {
        let kind: PaneContentKind
        let serverName: String
    }
    /// In Pane order.
    var leftOutViews: [LeftOutView] = []
    /// Where each captured Tab and view was.
    var origins = CaptureOrigins()
    /// The folder behind each captured Tab and Git Status Pane.
    var folders = CapturedFolders()
    /// The runtime Tab behind each captured Tab, by slot, for Terminal Panes.
    var tabIDs: [Int: [UUID]] = [:]
    /// The runtime Tabs saved as the root only because they are remote and
    /// there was no server folder to measure from. Their note doesn't mean the
    /// folder is uncertain: the root is what a save gives them.
    var remoteTabsWithoutAServer: Set<UUID> = []
    /// The runtime Pane behind each slot.
    var paneIDs: [Int: UUID] = [:]

    /// Reads the folder on this Mac a Tab is in right now, or nil when it has
    /// none that is absolute, as a remote Tab never has. The live value is read on purpose: this runs
    /// from a menu or button action, not from a view update.
    @MainActor
    static func workingDirectory(of tab: TabRuntime) -> String? {
        guard !tab.isRemote else { return nil }
        let candidates = [tab.terminal.workingDirectory, tab.workingDirectory, tab.terminal.configuration.workingDirectory]
        for candidate in candidates {
            if let candidate, candidate.hasPrefix("/") { return Project.standardizedRoot(candidate) }
        }
        return nil
    }

    /// `root` is the folder Tabs are made relative to. Nil derives it from
    /// the Session: the anchor Tab's folder (the first leaf Pane's first Tab,
    /// as auto-naming does), else the first Terminal Tab that has one, else
    /// `homeDirectory`. A remote Tab's folder is on its server, so it is
    /// never the root.
    ///
    /// `localRoots` replaces `root` for measuring what is on this Mac: each
    /// folder is made relative to the first of them that contains it.
    /// `rootPath` stays `root`.
    ///
    /// `remote` is where the Project opens, nil for this Mac. `sessionRemote`
    /// is the server the Session itself opened on, when it may be another
    /// one or another folder. Tabs and views on either are kept, each measured
    /// from its own server's folder; `sessionRemote`'s folder counts when both
    /// are one server.
    ///
    /// With `part`, the capture is as if the Session had nothing else. `asking`
    /// is only for a Tab whose folder isn't known otherwise.
    ///
    /// `links` is what the disk said. A folder that isn't in the root by its
    /// path and has no answer is in `folders.questions`, or counts as one whose
    /// disk doesn't answer.
    ///
    /// `project` is the Session's Project as stored now. A Tab that couldn't use
    /// its folder is saved with it while the Tab is still where Batty put it and
    /// `project` still has that folder; nil counts as having it. `base`, for a
    /// draft that is compared with it, counts too: a folder changed in the
    /// Project meanwhile is no change in this Session.
    ///
    /// `gitDirectory` reads a Git Status Pane's folder; the default reads the
    /// live content, and tests supply their own so no real watcher starts.
    @MainActor
    static func capture(
        session: SessionRuntime,
        root requestedRoot: String? = nil,
        localRoots: [String] = [],
        homeDirectory: String = NSHomeDirectory(),
        remote: ProjectRemote? = nil,
        sessionRemote: ProjectRemote? = nil,
        part: SessionServerPart? = nil,
        asking: AskingFolder? = nil,
        links: FolderLinks,
        savedIn project: Project? = nil,
        base: Project? = nil,
        gitDirectory: @MainActor (PaneRuntime) -> String? = { gitDirectory(of: $0) }
    ) -> SessionProjectCapture {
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

        // Nothing is measured from the placeholder.
        var folders = CapturedFolders(root: root, localRoots: rootIsFallback ? [] : localRoots.isEmpty ? [root] : localRoots, links: links)
        folders.sessionID = session.id
        func serverHome(_ pin: String) -> String? {
            SessionTerminalHome.serverHome(of: SessionTerminalHome.terminalTabs(of: tree, on: pin), asking: asking)
        }
        let servers = [sessionRemote, remote].compactMap { $0 }
        for server in servers { folders.addServer(server.serverKeyHash, folder: server.rootPath, home: serverHome(server.serverKeyHash)) }
        let hasServerFolder = folders.hasServerFolder
        // The user may choose one of these for the Project later.
        for pin in SessionTerminalHome.terminalTabs(of: tree, on: part?.pin).compactMap({ $0.remote?.server.pin }) {
            folders.addServer(pin, folder: "", home: serverHome(pin))
        }
        var remoteTabsWithoutAServer: Set<UUID> = []
        var slot = 0
        var notes: [ProjectEditorField: String] = [:]
        var tabIDs: [Int: [UUID]] = [:]
        var paneIDs: [Int: UUID] = [:]
        var origins = CaptureOrigins()
        origins.measuredFor = remote
        // Taken as certain here; `ProjectValidator` words the notes again.
        let opensIn = CaptureOrigins.Place(remote)
        var focusedSlot = 0
        var fractions: [[Double]] = []
        if let homeRootNote { notes[.root] = homeRootNote }

        let saved = project.map { [$0] + [base].compactMap { $0 } }
        let savedFolders = saved.map { Set($0.flatMap { $0.layout.panes.flatMap(\.tabs).map(\.workingDirectory) }) }
        let savedPaths = saved.map { Set($0.flatMap { project in project.layout.panes.flatMap(\.tabs).compactMap { project.resolvedPath($0.workingDirectory) } }) }
        func meantFolder(of tab: TabRuntime, in cwd: String) -> UnopenedProjectFolder? {
            guard let meant = tab.unopenedProjectFolder, let openedAt = meant.openedAt, let path = meant.path,
                  savedFolders?.contains(meant.relative) ?? true || savedPaths?.contains(path) ?? true,
                  folders.isSameFolder(cwd, openedAt)
            else { return nil }
            return meant
        }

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
                let runtimeTabs = SessionTerminalHome.tabs(of: pane, on: part?.pin)
                tabIDs[slot] = runtimeTabs.map(\.id)
                let tabs = runtimeTabs.enumerated().map { index, tab -> ProjectTab in
                    var directory = "."
                    let field = ProjectEditorField.tabDirectory(slot: slot, tab: index)
                    let origin = CaptureOrigins.Place(tab.remote?.server)
                    origins.tabs[slot, default: []].append(origin)
                    // A remote Tab's folder is only ever relative to a server folder.
                    if tab.isRemote {
                        let cwd = SessionTerminalHome.remoteFolder(of: tab, asking: asking)
                        if let relative = cwd.flatMap({ folders.add($0, at: field, on: origin).path }) {
                            directory = relative
                        } else if hasServerFolder || remote == nil {
                            if cwd == nil { origins.unknownFolders.insert(field) }
                            if !hasServerFolder { remoteTabsWithoutAServer.insert(tab.id) }
                            notes[field] = CaptureText.resetTab(from: origin, to: opensIn, isMeasured: cwd != nil)
                        }
                    } else if let cwd = workingDirectory(of: tab) {
                        let meant = meantFolder(of: tab, in: cwd)
                        let measured = folders.add(meant?.path ?? cwd, at: field, on: origin, meant: meant)
                        if let relative = measured.path {
                            directory = relative
                        } else if measured.isUnanswered {
                            origins.unanswered.insert(field)
                            notes[field] = CaptureText.unansweredTab(keepsSaved: false)
                        } else {
                            notes[field] = CaptureText.resetTab(from: origin, to: opensIn, isMeasured: false)
                        }
                    }
                    let title = tab.titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ProjectTab(title: title?.isEmpty == false ? title : nil, workingDirectory: directory, startupCommand: tab.projectStartupCommand)
                }
                let active = runtimeTabs.firstIndex { $0.id == pane.activeTabID } ?? 0
                return ProjectPane(kind: .terminal, tabs: tabs, activeTab: active)
            case .gitStatus:
                var repository: String?
                let origin = CaptureOrigins.Place(pane.source.server)
                origins.views[slot] = origin
                if let path = gitDirectory(pane) {
                    let server = pane.source.server
                    let measured = folders.add(path, at: .repository(slot: slot), on: origin)
                    if let relative = measured.path {
                        repository = relative == "." ? nil : relative
                    } else if measured.isUnanswered {
                        origins.unanswered.insert(.repository(slot: slot))
                        notes[.repository(slot: slot)] = CaptureText.unansweredView(keepsSaved: false)
                    } else {
                        notes[.repository(slot: slot)] = CaptureText.resetView(from: origin, to: opensIn, isMeasured: server != nil, projectPin: remote?.serverKeyHash)
                    }
                }
                return savedView(pane, repositoryPath: repository)
            case .processStatus, .systemMetrics:
                origins.views[slot] = CaptureOrigins.Place(pane.source.server)
                return savedView(pane)
            case .lmStudioDashboard, .storage:
                return savedView(pane)
            case .logs:
                origins.views[slot] = CaptureOrigins.Place(pane.source.server)
                return savedView(pane)
            case .unavailable:
                return savedView(pane)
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

        let kept = Self.localLayout(of: tree.root, keeping: Set(servers.map(\.serverKeyHash)), part: part)
        var topology = kept.root.map(captureNode) ?? .pane(.terminal())
        // The visible Panes may all have been left out.
        if part != nil, topology.panes.allSatisfy(\.isHidden) {
            topology = topology.mappingPanes { _, pane in
                var pane = pane
                pane.isHidden = false
                return pane
            }
        }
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
            origins.tabs = Dictionary(uniqueKeysWithValues: origins.tabs.map { (swap[$0.key] ?? $0.key, $0.value) })
            origins.views = Dictionary(uniqueKeysWithValues: origins.views.map { (swap[$0.key] ?? $0.key, $0.value) })
            // Column-major sizes are [columns], [left rows], [right rows]. A
            // row-major grid has one row split and the same column split in
            // each row, so the left column's rows and the column split carry.
            if fractions.count == 3 {
                fractions = [fractions[1], fractions[0], fractions[0]]
            }
            func moved(_ field: ProjectEditorField) -> ProjectEditorField {
                switch field {
                case .tabDirectory(let slot, let tab): .tabDirectory(slot: swap[slot] ?? slot, tab: tab)
                case .repository(let slot): .repository(slot: swap[slot] ?? slot)
                default: field
                }
            }
            notes = Dictionary(uniqueKeysWithValues: notes.map { (moved($0.key), $0.value) })
            origins.unknownFolders = Set(origins.unknownFolders.map(moved))
            origins.unanswered = Set(origins.unanswered.map(moved))
            folders.reorder(moved)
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
            leftOutViews: kept.leftOut,
            origins: origins,
            folders: folders,
            tabIDs: tabIDs,
            remoteTabsWithoutAServer: remoteTabsWithoutAServer,
            paneIDs: paneIDs
        )
    }

    /// What a view Pane shows, as a Project has it. `repositoryPath` is a Git
    /// Status Pane's folder, measured by the caller.
    @MainActor
    static func savedView(_ pane: PaneRuntime, repositoryPath: String? = nil) -> ProjectPane {
        switch pane.kind {
        case .terminal, .processStatus, .systemMetrics, .lmStudioDashboard, .storage:
            return ProjectPane(kind: pane.kind)
        case .gitStatus:
            return ProjectPane(kind: .gitStatus, repositoryPath: repositoryPath == "." ? nil : repositoryPath)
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

    /// The folder that a Git Status Pane reads, in full.
    @MainActor
    static func gitDirectory(of pane: PaneRuntime) -> String? {
        if let restoring = pane.content as? RemoteViewRestoringPaneContent, case .gitStatus(let path) = restoring.restored.spec { return path }
        return (pane.content as? GitStatusPaneContent)?.directoryPath
    }

    /// `root` without the view Panes that read a server, except those reading
    /// a server whose pin is in `keptPins`, or nil when none is left (the
    /// Project then gets one plain Terminal Pane). `leftOut` lists the Panes
    /// removed. With `part`, whatever isn't on its server goes too.
    @MainActor
    private static func localLayout(of root: SplitTreeNode, keeping keptPins: Set<String>, part: SessionServerPart?) -> (root: SplitTreeNode?, leftOut: [LeftOutView]) {
        var pruned: SplitTreeNode? = root
        var leftOut: [LeftOutView] = []
        for pane in root.allLeafPanes {
            if let part, pane.kind == .terminal ? SessionTerminalHome.tabs(of: pane, on: part.pin).isEmpty : pane.source.server?.pin != part.pin {
                pruned = pruned.flatMap { SplitTreeNode.removingPane(pane.id, from: $0) }
                continue
            }
            guard pane.kind != .terminal, let server = pane.source.server, !keptPins.contains(server.pin) else { continue }
            pruned = pruned.flatMap { SplitTreeNode.removingPane(pane.id, from: $0) }
            leftOut.append(LeftOutView(kind: pane.kind, serverName: server.name))
        }
        return (pruned, leftOut)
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
    static func derivedRoot(of tree: SplitTree) -> String? {
        let anchor = tree.root.firstLeafPane
        if anchor.kind == .terminal, let first = anchor.tabs.first, !first.isRemote, let cwd = workingDirectory(of: first) {
            return cwd
        }
        for pane in tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs where !tab.isRemote {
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

    static func shape(of topology: ProjectLayoutNode) -> ProjectLayoutNode {
        topology.mappingPanes { _, _ in .terminal() }
    }

    private static let columnMajorGridShape = ProjectLayoutNode.split(direction: .horizontal, children: [
        .split(direction: .vertical, children: [.pane(.terminal()), .pane(.terminal())]),
        .split(direction: .vertical, children: [.pane(.terminal()), .pane(.terminal())]),
    ])

    /// This capture with the folder the Project has saved for each Tab and
    /// Git Status Pane whose disk didn't answer, and for each server Tab whose
    /// folder isn't known, as when it wasn't connected since the launch or its
    /// terminal is gone. `base` is the Project as
    /// `session` last matched it.
    @MainActor
    func keepingUnansweredFolders(of session: SessionRuntime, base: Project?) -> SessionProjectCapture {
        guard let base, !origins.unanswered.isEmpty || !origins.unknownFolders.isEmpty else { return self }
        let tabs = session.tree.allPanes.flatMap(\.tabs)
        let slotsMatch = layout.hasSameArrangement(as: base.layout)
        var result = self
        func savedFolder(_ field: ProjectEditorField) -> String? {
            switch field {
            case .tabDirectory(let slot, let index):
                // By the Tab's own place in the Project, since it may have moved.
                guard let id = tabIDs[slot]?[index], let runtime = tabs.first(where: { $0.id == id }) else { return nil }
                guard let seed = runtime.projectBackgroundSeed, let tab = seed.tab else {
                    return Self.folderOfUnplacedTab(runtime, among: tabs, in: base.layout, at: slotsMatch ? (slot, index) : nil)
                }
                // After a save that couldn't match the Tabs, the place can be
                // another Tab's.
                guard runtime.startupCommandRecord != .unsure || (slotsMatch && seed.slot == slot && tab == index) else { return nil }
                return base.layout.folder(at: .tabDirectory(slot: seed.slot, tab: tab))
            case .repository:
                return slotsMatch ? base.layout.folder(at: field) : nil
            default:
                return nil
            }
        }
        for (field, folder) in result.folders.keepSaved(savedFolder) {
            result.layout.setFolder(folder, at: field)
            result.notes[field] = CaptureText.unanswered(field, keepsSaved: true)
        }
        for field in origins.unknownFolders {
            guard let folder = savedFolder(field) else { continue }
            result.layout.setFolder(folder, at: field)
            result.notes[field] = nil
            result.origins.unknownFolders.remove(field)
        }
        return result
    }

    /// The folder that `layout`, what the Session last showed, has for `tab`:
    /// one that Batty didn't open at a place of the saved Project, as after an
    /// attach to what runs of it. By its name, else as the only one that is
    /// left, else by `place`, where it is now. Nil in doubt, and for a Tab that
    /// the user opened.
    @MainActor
    private static func folderOfUnplacedTab(_ tab: TabRuntime, among tabs: [TabRuntime], in layout: ProjectLayout, at place: (slot: Int, tab: Int)?) -> String? {
        func isUnplaced(_ tab: TabRuntime) -> Bool { tab.isRemote && tab.projectBackgroundSeed == nil && tab.startupCommandRecord == .unsure }
        guard isUnplaced(tab) else { return nil }
        let shown = layout.panes.flatMap(\.tabs)
        let names = tabs.filter(isUnplaced).compactMap { StartupCommandText.normalized($0.titleOverride) }
        func isCertain(_ name: String) -> Bool {
            names.filter { $0 == name }.count == 1 && shown.filter { $0.titleText == name }.count == 1
        }
        if let name = StartupCommandText.normalized(tab.titleOverride), isCertain(name) {
            return shown.first { $0.titleText == name }?.workingDirectory
        }
        func isLeft(_ tab: ProjectTab) -> Bool { !(tab.titleText.map(isCertain) ?? false) }
        let folders = Set(shown.filter(isLeft).map(\.workingDirectory))
        if folders.count == 1 { return folders.first }
        guard let place else { return nil }
        let there = layout.panes[place.slot].tabs[place.tab]
        return isLeft(there) ? there.workingDirectory : nil
    }

    /// `path` relative to `root`. Compared as they are first; if that fails,
    /// again with the links followed on both sides (`/tmp` and `/private/tmp`
    /// name one folder).
    static func relativePath(of path: String, in root: String, links: FolderLinks) -> RelativeFolder {
        let candidate = Project.standardizedRoot(path)
        let base = Project.standardizedRoot(root)
        guard candidate.hasPrefix("/"), base.hasPrefix("/") else { return .outside }
        if let relative = lexicalRelativePath(candidate, in: base) { return .inside(relative) }
        switch (links.resolved(candidate), links.resolved(base)) {
        case (.path(let candidate), .path(let base)): return lexicalRelativePath(candidate, in: base).map(RelativeFolder.inside) ?? .outside
        case (.notAsked, _), (_, .notAsked): return .notAsked
        default: return .noAnswer
        }
    }

    /// `path` relative to a folder on a server, lexically. A `~/…` root
    /// also matches an absolute path under a `/Users/<name>` or
    /// `/home/<name>` home, since a server reports absolute folders, and a
    /// `~/…` path matches an absolute root when the server's `home` is known.
    static func remoteRelativePath(of path: String, in root: String, home: String? = nil) -> String? {
        guard !root.isEmpty else { return nil }
        let base = standardizedServerPath(root)
        var candidate = standardizedServerPath(path)
        if let home, base.hasPrefix("/") { candidate = SessionTerminalHome.expanding(candidate, home: home) }
        if let relative = lexicalRelativePath(candidate, in: base) { return relative }
        guard base.hasPrefix("~"), candidate.hasPrefix("/") else { return nil }
        let parts = candidate.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Users" || parts[0] == "home" else { return nil }
        let rest = parts.dropFirst(2).joined(separator: "/")
        return lexicalRelativePath(rest.isEmpty ? "~" : "~/" + rest, in: base)
    }

    /// A folder on a server without `.` and `..` parts, keeping a leading `~`.
    static func standardizedServerPath(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return Project.standardizedRoot(path) }
        let rest = Project.standardizedRoot("/" + path.dropFirst())
        return rest == "/" ? "~" : "~" + rest
    }

    static func lexicalRelativePath(_ path: String, in root: String) -> String? {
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
        nameForRoot: @MainActor (String) -> String?
    ) -> String {
        if let title = givenTitle(of: session) { return title }
        if !capture.rootIsFallback, let name = nameForRoot(capture.rootPath), !name.isEmpty { return name }
        return ProjectEditorViewModel.untitledName
    }

    /// The same for a Session whose terminals are all on one server: the last
    /// part of its folder there. Nothing is read from this Mac, not even its
    /// home folder.
    @MainActor
    static func suggestedName(session: SessionRuntime, remoteFolder: String, serverHome: String?) -> String {
        if let title = givenTitle(of: session) { return title }
        return nameForRemoteFolder(remoteFolder, serverHome: serverHome) ?? ProjectEditorViewModel.untitledName
    }

    /// The last part of a folder on a server, or nil for the home folder and
    /// other non-project folders there.
    static func nameForRemoteFolder(_ remoteFolder: String, serverHome: String?) -> String? {
        // Without the home, `contains` can't tell that `~` is it.
        guard remoteFolder != "~", !NonProjectDirectory.contains(remoteFolder, home: serverHome ?? "~", temporaryDirectory: "/tmp"),
              let last = remoteFolder.split(separator: "/").last
        else { return nil }
        let name = RemoteAgentLabels.strippingControls(String(last)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The title the user gave `session`, or nil for the default "Session N".
    @MainActor
    private static func givenTitle(of session: SessionRuntime) -> String? {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || AppStateStore.isDefaultSessionTitle(title) ? nil : title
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
            layout: layout
        )
        draft.captureNotes = notes
        draft.leftOutViews = leftOutViews
        draft.captureOrigins = origins
        draft.capturedFolders = folders
        draft.rootNeedsChoosing = rootIsFallback
        return draft
    }

    /// The stored Project with its layout replaced whole by this capture.
    /// Name, root, symbol, color, the run toggle, the approval, sharing and
    /// the shared image carry over; `SaveSessionAsProject` fills in the rest
    /// of the Session's state. This capture must have been made against
    /// `project.storedRootPath`.
    func updateDraft(of project: Project) -> ProjectDraft {
        var draft = ProjectDraft(stored: project)
        draft.layout = layout
        draft.captureNotes = notes
        draft.leftOutViews = leftOutViews
        draft.captureOrigins = origins
        draft.capturedFolders = folders
        return draft
    }
}
