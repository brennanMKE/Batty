// ProjectTreeBuilder.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectTreeBuilder")

public enum ProjectOpenError: Error, Equatable, LocalizedError {
    case unknownProject(UUID)
    case noWindow
    case invalidRoot(String)
    case rootMissing(String)
    case rootNotADirectory(String)
    /// The disk or server this folder is on didn't answer in time.
    case folderNotAnswering(String)
    /// The Project, by name, opens on this Mac and names no folder here.
    case noLocalFolder(String)
    case cancelled
    /// The Project opens on this server and Remote Terminals is off.
    case remoteOff(String)
    /// The Project, by name, already runs in this Mac's own Belfry, in so many
    /// terminals. For a `batty` call, which can't be asked.
    case runningInBelfry(String, terminals: Int)
    /// The Project's server didn't open it.
    case onServer(ProjectRunProblem)

    public var errorDescription: String? {
        switch self {
        case .unknownProject:
            String(localized: "That Project no longer exists.")
        case .noWindow:
            String(localized: "There is no window to open the Project in.")
        case .invalidRoot(let path):
            String(localized: "The Project folder \u{201C}\(path)\u{201D} is not an absolute path.")
        case .rootMissing(let path):
            String(localized: "\u{201C}\(path)\u{201D} doesn't exist on this Mac.", comment: "Opening a Project failed; the argument is its root folder")
        case .rootNotADirectory(let path):
            String(localized: "\u{201C}\(path)\u{201D} on this Mac isn't a folder.", comment: "Opening a Project failed; the argument is its root folder")
        case .folderNotAnswering(let path):
            String(localized: "Batty can't reach \u{201C}\(path)\u{201D}. The disk or server it is on isn't answering.", comment: "Opening a Project failed; the argument is one of its folders")
        case .noLocalFolder(let name):
            String(localized: "\u{201C}\(name)\u{201D} has no folder on this Mac.", comment: "Opening a Project on this Mac failed; the argument is the Project's name")
        case .cancelled:
            String(localized: "Opening the Project was cancelled.")
        case .remoteOff(let server):
            String(localized: "This Project opens on \(server). Turn on Remote Terminals in Settings to open it here.", comment: "A Project that opens on a Belfry server can't open while Remote Terminals is off; the argument is the server's name")
        case .runningInBelfry(let name, _):
            ProjectRunningRequest.title(projectName: name)
        case .onServer(let problem):
            problem.message
        }
    }
}

/// Replays a `ProjectLayout` topology as a `SplitTree` through the same
/// `SplitTree.splitPane` machinery a user's own splits go through, so ratios
/// come out of the #0255 chain equalization exactly as they would by hand.
@MainActor
enum ProjectTreeBuilder {
    typealias ContentFactory = @MainActor (PaneContentKind) -> (any PaneContentLifecycle)?

    /// The server a remote Project's Git Status, Process Status, System
    /// Metrics and Logs Panes read. The caller decides it from the remote
    /// views gate. `waitsForServers` builds each as a placeholder
    /// (`RemoteViewRestoringPaneContent`) that nothing subscribes from until
    /// the paired servers load and `AppStateStore.resolveRestoredRemoteViews`
    /// gives it live content.
    struct RemoteViews {
        var server: RemoteServerRef
        var waitsForServers = false
        var data: any RemoteDataSubscribing = GatewayRemoteData.shared
        var capabilities: @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] }
    }

    /// Throws before constructing anything when the Project root is unusable,
    /// or when a Tab's directory doesn't answer: its startup command would
    /// otherwise run in the wrong folder.
    /// A Tab or repository directory that is missing, or that escapes the
    /// root, falls back to the root instead of failing the open.
    /// Looks at no disk: `presence` answers for every folder of
    /// `ProjectOpenTarget.folders`.
    /// `checkBackground` checks each Pane's and Tab's own background before it
    /// is applied; the caller records any problem it finds. Sizes, the active
    /// Tab and each Pane's background are restored here, before any view
    /// exists; hidden Panes and focus need the Session and are restored by
    /// `WindowRuntime.addProjectSession`. Each Terminal Pane and its stored
    /// Tabs are stamped with the slot they opened as and the value applied,
    /// so a later Project save can reach the ones still following it.
    ///
    /// `runTab` gives the Tab at a place of `project.layout` for a Project that
    /// already runs on its server, in place of one found by its slot. Those
    /// places are the saved ones only when `placesAreSaved`; without it nothing
    /// is stamped. `canSplit` is a seam for a Split that fails.
    static func build(
        project: Project,
        contentFactory: ContentFactory? = nil,
        gitStatusContent: ((String) -> (any PaneContentLifecycle)?)? = nil,
        logsContent: @escaping (LogsStreamSettings) -> (any PaneContentLifecycle)? = { LogsPaneContent(settings: $0) },
        isSessionSelected: Bool,
        flags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        presence: (String) -> FolderPresence,
        checkBackground: (TerminalBackgroundSettings) -> TerminalBackgroundSettings = { $0 },
        target: ProjectOpenTarget? = nil,
        remoteTab: @escaping (RemoteServerRef, RemoteTerminalRequest) -> RemoteTabSpec = { RemoteTabSpec(server: $0, request: $1) },
        remoteViews requestedViews: RemoteViews? = nil,
        runTab: ((_ pane: Int, _ tab: Int) -> RemoteTabSpec)? = nil,
        placesAreSaved: Bool = true,
        canSplit: () -> Bool = { true }
    ) throws -> SplitTree {
        // The server Mac rule can root a remote Project at its remote folder
        // here, so every local path resolves against the target's root.
        var rooted = project
        let remoteTarget: (server: RemoteServerRef, root: String, localRoot: String?)?
        switch target {
        case .thisMac(let root):
            rooted.rootPath = root
            remoteTarget = nil
        case .remote(let server, let root, let localRoot):
            remoteTarget = (server, root, localRoot)
        case nil:
            remoteTarget = nil
        }
        // Only a Project that opens on a server reads it from its views.
        let remoteViews = remoteTarget == nil ? nil : requestedViews
        let viewRemote = remoteViews == nil ? nil : project.remote
        // A remote Project builds without its local folder; only local views need it.
        let root: String
        let hasLocalRoot: Bool
        if let remoteTarget {
            root = rooted.resolve(".")?.path ?? rooted.storedRootPath
            hasLocalRoot = remoteTarget.localRoot != nil
        } else {
            guard rooted.hasLocalFolder else { throw ProjectOpenError.noLocalFolder(project.name) }
            guard let rootURL = rooted.resolve(".") else { throw ProjectOpenError.invalidRoot(rooted.rootPath) }
            root = rootURL.path
            switch presence(root) {
            case .folder: break
            case .notAFolder: throw ProjectOpenError.rootNotADirectory(root)
            case .missing: throw ProjectOpenError.rootMissing(root)
            case .noAnswer: throw ProjectOpenError.folderNotAnswering(root)
            }
            for pane in project.layout.panes where pane.kind == .terminal {
                for path in pane.tabs.compactMap({ rooted.resolve($0.workingDirectory)?.path }) where presence(path) == .noAnswer {
                    throw ProjectOpenError.folderNotAnswering(path)
                }
            }
            hasLocalRoot = true
        }

        func directory(_ relative: String) -> (path: String, unopened: UnopenedProjectFolder?) {
            func fallBack(_ problem: UnopenedProjectFolder.Problem) -> (String, UnopenedProjectFolder?) {
                logger.notice("project-open: folder can't be used; using root problem=\(String(describing: problem), privacy: .public) relative=\(relative, privacy: .private)")
                return (root, UnopenedProjectFolder(root: root, relative: relative, problem: problem, openedAt: root))
            }
            guard let path = rooted.resolvedPath(relative) else { return fallBack(.outsideRoot) }
            switch presence(path) {
            case .folder: return (path, nil)
            case .missing: return fallBack(.missing)
            case .notAFolder: return fallBack(.notAFolder)
            // Stopped above for a Tab. Marked all the same, so that no
            // command can run in the root for it.
            case .noAnswer: return fallBack(.noAnswer)
            }
        }

        func terminalTab(_ tab: ProjectTab, paneIndex: Int, tabIndex: Int, title: String?, background: TerminalBackgroundSettings?) -> TabRuntime {
            guard let remoteTarget, let remote = project.remote else {
                let folder = directory(tab.workingDirectory)
                let runtime = TabRuntime(titleOverride: title, workingDirectory: folder.path, backgroundOverride: background)
                runtime.unopenedProjectFolder = folder.unopened
                runtime.projectStartFolder = ProjectStartFolder(root: root, relative: tab.workingDirectory, path: folder.path)
                return runtime
            }
            if let spec = runTab?(paneIndex, tabIndex) {
                return TabRuntime(titleOverride: title, backgroundOverride: background, remote: spec)
            }
            let request = ProjectSlotRequest(
                projectID: project.id, paneIndex: paneIndex, tabIndex: tabIndex,
                workingDirectory: remote.directory(tab.workingDirectory), projectName: project.name, terminalDescription: title)
            let spec = remoteTab(remoteTarget.server, .projectSlot(request))
            return TabRuntime(titleOverride: title, backgroundOverride: background, remote: spec)
        }

        struct Slot {
            var kind: PaneContentKind
            var tabs: [TabRuntime]?
            var path: String?
            var stored: ProjectPane?
            var missingFolder = false
            var server: RemoteServerRef?
        }

        func logsSettings(_ stored: ProjectPane) -> LogsStreamSettings {
            LogsStreamSettings(
                predicate: stored.logPredicate ?? "",
                level: stored.logLevel.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default
            )
        }

        // Filled once the first Pane exists. A server view's factory runs
        // while its Pane is created, so it sees every Pane built before it.
        final class TreeBox { weak var tree: SplitTree? }
        let treeBox = TreeBox()
        let tabLookup: (UUID) -> TabRuntime? = { id in treeBox.tree?.allPanes.flatMap(\.tabs).first { $0.id == id } }

        func remoteSpec(for slot: Slot) -> HostLayoutRestorer.ViewSpec? {
            switch slot.kind {
            case .gitStatus: slot.path.map { .gitStatus(path: $0) }
            case .processStatus: .processStatus(target: nil, pinnedIdentity: nil)
            case .systemMetrics: .systemMetrics(sort: .default)
            case .logs: slot.stored.map { .logs(logsSettings($0)) }
            case .terminal, .lmStudioDashboard, .storage, .unavailable: nil
            }
        }

        // A server Process Status follows the active Tab of a terminal Pane
        // built before it whose Tab is a remote Tab on that server
        // (`mostRecentTerminalTab(on:)`), else selects nothing. Decided at creation: retargeting later would subscribe
        // before the Pane is set up.
        func resolvedSpec(_ spec: HostLayoutRestorer.ViewSpec, on server: RemoteServerRef) -> HostLayoutRestorer.ViewSpec {
            guard case .processStatus = spec else { return spec }
            let target = treeBox.tree?.mostRecentTerminalTab(on: .server(server)).map { ProcessStatusPaneContent.Target.followingTab($0.id) }
            return .processStatus(target: target, pinnedIdentity: nil)
        }

        func slot(for pane: ProjectPane, index paneIndex: Int) -> Slot {
            switch pane.kind {
            case .terminal:
                let tabs = pane.tabs.enumerated().map { tabIndex, tab in
                    let title = tab.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let background = tab.background.map(checkBackground)
                    let runtime = terminalTab(
                        tab, paneIndex: paneIndex, tabIndex: tabIndex,
                        title: (title?.isEmpty ?? true) ? nil : title, background: background)
                    runtime.projectStartupCommand = tab.startupCommand
                    if background != nil, background?.imagePath == nil { runtime.pendingTabImage = tab.image }
                    return runtime
                }
                return Slot(kind: .terminal, tabs: tabs.isEmpty ? nil : tabs, path: nil)
            case .gitStatus:
                return gitStatusSlot(for: pane)
            case .processStatus, .systemMetrics:
                return Slot(kind: pane.kind, tabs: nil, path: nil, server: remoteViews?.server)
            case .lmStudioDashboard:
                return Slot(kind: pane.kind, tabs: nil, path: nil)
            case .logs:
                // With the flag off nothing runs, and a save writes the stored Pane back.
                guard PaneContentKind.logs.isOffered(flags: flags) else {
                    return Slot(kind: .unavailable, tabs: nil, path: nil, stored: pane)
                }
                return Slot(kind: .logs, tabs: nil, path: nil, stored: pane, server: remoteViews?.server)
            case .storage:
                guard PaneContentKind.storage.isOffered(flags: flags) else {
                    return Slot(kind: .unavailable, tabs: nil, path: nil, stored: pane)
                }
                return Slot(kind: .storage, tabs: nil, path: nil)
            case .unavailable:
                return Slot(kind: .unavailable, tabs: nil, path: nil, stored: pane)
            }
        }

        // The one place a Git Status slot's source is chosen. With a view
        // server it reads the Project folder there; otherwise, without the
        // folder here, a remote Project's Git Status says it needs it.
        func gitStatusSlot(for pane: ProjectPane) -> Slot {
            if let remoteViews, let viewRemote {
                return Slot(kind: .gitStatus, tabs: nil, path: viewRemote.directory(pane.repositoryPath ?? "."), server: remoteViews.server)
            }
            guard hasLocalRoot else {
                return Slot(kind: .gitStatus, tabs: nil, path: root, missingFolder: true)
            }
            return Slot(kind: .gitStatus, tabs: nil, path: directory(pane.repositoryPath ?? ".").path)
        }

        // An `.unavailable` slot always gets its `UnavailableViewPaneContent`;
        // otherwise an explicit `contentFactory` wins. `gitStatusContent`
        // exists so a unit test can observe the resolved repository path
        // without constructing a real FSEventStream-backed conformer.
        func factory(for slot: Slot) -> ContentFactory? {
            if slot.kind == .unavailable, let stored = slot.stored {
                return { _ in UnavailableViewPaneContent(storedPane: stored) }
            }
            if let contentFactory { return contentFactory }
            if let server = slot.server, let remoteViews, let spec = remoteSpec(for: slot) {
                return { kind in
                    let spec = resolvedSpec(spec, on: server)
                    if remoteViews.waitsForServers {
                        let restored = HostLayoutRestorer.RestoredRemoteView(
                            record: HostLayoutSnapshot.RemoteView.Record(pin: server.pin, kind: kind), spec: spec, pinned: nil)
                        return RemoteViewRestoringPaneContent(restored: restored, tabLookup: tabLookup)
                    }
                    switch spec {
                    case .gitStatus(let path):
                        return GitStatusPaneContent(directoryPath: path, server: server, data: remoteViews.data, capabilities: remoteViews.capabilities)
                    case .processStatus(let target, _):
                        return ProcessStatusPaneContent(server: server, target: target, tabLookup: tabLookup, data: remoteViews.data)
                    case .systemMetrics:
                        return SystemMetricsPaneContent(server: server, data: remoteViews.data)
                    case .logs(let settings):
                        return LogsPaneContent(settings: settings, server: server, data: remoteViews.data, capabilities: remoteViews.capabilities)
                    case .lmStudioDashboard, .storage, .unavailable:
                        // `remoteSpec(for:)` gives none of them.
                        return nil
                    }
                }
            }
            if slot.missingFolder, let path = slot.path {
                return { _ in MissingFolderGitStatusSource.content(path: path) }
            }
            if slot.kind == .logs, let stored = slot.stored {
                let settings = logsSettings(stored)
                return { _ in logsContent(settings) }
            }
            guard slot.kind == .gitStatus, let gitStatusContent, let path = slot.path else { return nil }
            return { _ in gitStatusContent(path) }
        }

        let layoutRoot = project.layout.root
        let first = slot(for: layoutRoot.firstPane, index: 0)
        let tree = SplitTree.withFirstPane(
            kind: first.kind,
            path: first.path,
            tabs: first.tabs,
            contentFactory: factory(for: first),
            source: first.server.map(PaneSource.server) ?? .thisMac,
            isSessionSelected: isSessionSelected
        )
        treeBox.tree = tree
        let firstPane = tree.focusedPane

        var slotPanes: [(ProjectPane, PaneRuntime)] = []
        var chains: [[PaneRuntime]] = []

        // `anchor` is the existing Pane that becomes `node`'s first leaf.
        // All of a split's siblings are created before any child is
        // expanded, so each split sequence matches the by-hand one
        // `PaneLayout.apply(to:)` performs for the same arrangement. Each
        // split's anchors are recorded in pre-order, the order of
        // `ProjectLayout.splitFractions`.
        // `offset` is the slot index of `node`'s first Pane.
        func expand(_ node: ProjectLayoutNode, anchor: PaneRuntime, offset: Int) {
            guard case .split(let direction, let children) = node else {
                if case .pane(let pane) = node { slotPanes.append((pane, anchor)) }
                return
            }
            var offsets: [Int] = []
            var next = offset
            for child in children {
                offsets.append(next)
                next += child.panes.count
            }
            let chainIndex = chains.count
            chains.append([])
            var anchors = [anchor]
            defer { chains[chainIndex] = anchors }
            var previous = anchor
            for (childIndex, child) in children.enumerated().dropFirst() {
                guard canSplit() else { return }
                let spec = slot(for: child.firstPane, index: offsets[childIndex])
                guard let created = tree.splitPane(
                    id: previous.id,
                    direction: direction,
                    kind: spec.kind,
                    path: spec.path,
                    tabs: spec.tabs,
                    contentFactory: factory(for: spec),
                    source: spec.server.map(PaneSource.server) ?? .thisMac,
                    isSessionSelected: isSessionSelected
                ) else {
                    logger.error("project-open: split failed; abandoning remaining slots")
                    return
                }
                anchors.append(created)
                previous = created
            }
            for (childIndex, (child, childAnchor)) in zip(children, anchors).enumerated() {
                expand(child, anchor: childAnchor, offset: offsets[childIndex])
            }
        }
        expand(layoutRoot, anchor: firstPane, offset: 0)

        let stampsSeeds = placesAreSaved && slotPanes.count == project.layout.paneCount
        for (index, (stored, runtime)) in slotPanes.enumerated() where runtime.kind == .terminal {
            if let active = stored.activeTab, runtime.tabs.indices.contains(active) {
                runtime.activeTabID = runtime.tabs[active].id
            }
            if let background = stored.background.map(checkBackground) {
                runtime.restoreBackgroundOverride(background)
                if background.imagePath == nil { runtime.pendingImage = stored.image }
            }
            guard stampsSeeds else { continue }
            runtime.projectBackgroundSeed = ProjectBackgroundSeed(slot: index, tab: nil, value: runtime.backgroundOverride)
            for t in stored.tabs.indices where runtime.tabs.indices.contains(t) {
                runtime.tabs[t].projectBackgroundSeed = ProjectBackgroundSeed(slot: index, tab: t, value: runtime.tabs[t].backgroundOverride)
            }
        }
        if let fractions = project.layout.validFractions(), fractions.count == chains.count {
            for (anchors, sizes) in zip(chains, fractions) where anchors.count == sizes.count {
                for index in 0..<(anchors.count - 1) {
                    let rest = sizes[index...].reduce(0, +)
                    guard rest > 0, let splitID = tree.root.splitID(left: anchors[index].id, right: anchors[index + 1].id) else { continue }
                    tree.updateRatio(forSplitID: splitID, to: sizes[index] / rest)
                }
            }
        }

        tree.focusedPaneID = firstPane.id
        tree.restartFocusHistory()
        return tree
    }
}

private extension SplitTreeNode {
    /// The split whose left side starts at `left` and right side at `right`:
    /// in a chain built by `splitPane`, the split that sizes `left`'s member.
    func splitID(left: UUID, right: UUID) -> UUID? {
        guard case .split(let id, _, _, let leftNode, let rightNode) = self else { return nil }
        if leftNode.firstLeafPaneID == left, rightNode.firstLeafPaneID == right { return id }
        return leftNode.splitID(left: left, right: right) ?? rightNode.splitID(left: left, right: right)
    }
}

private extension ProjectLayoutNode {
    var firstPane: ProjectPane {
        switch self {
        case .pane(let pane): pane
        case .split(_, let children): children[0].firstPane
        }
    }
}
