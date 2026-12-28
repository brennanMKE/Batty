// AppStateStore+ProjectRun.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectRun")

/// The running Project that a Session shows.
struct SessionRun: Hashable, Sendable {
    /// The server's pin.
    var pin: String
    var projectID: UUID
    /// The server's id for this run. The next start has another.
    var runID: String
}

/// The server and the folder there of what a Session shows.
struct SessionRunPlace: Equatable, Sendable {
    /// The server's pin.
    var pin: String
    /// As the start named it.
    var folder: String
}

/// A start that this Mac just sent.
struct ProjectRunStart: Equatable {
    var definition: ProjectRunDefinition
    /// The saved layout that `definition` was made from, for its `origins`. The
    /// stored one may have changed since.
    var layout: ProjectLayout
}

enum RunAttachResult {
    case opened(SessionRuntime, notShown: RunAttachPlan.NotShown)
    /// The Project was open on that server already. `withoutTab` are running
    /// terminals of it that no Tab there shows.
    case focused(SessionRuntime, withoutTab: [String])
    /// There is no terminal to show, so nothing opened.
    case nothingToShow(RunAttachPlan.NotShown)
    /// The Project doesn't open on that server any more. Nothing opened.
    case opensElsewhere
}

extension AppStateStore {
    /// Opens a Session on what runs of a Project on the server `pin`: one Tab
    /// for each terminal of the attach plan. Starts nothing and types nothing;
    /// the Tabs only carry the command that is saved for them.
    ///
    /// `terminals` is the server's list from just now. Without a `run`, each of
    /// them that runs gets a Tab. `start` is set only when these are the
    /// terminals of a start sent here, and gives the Tabs their saved look.
    /// `folders` are the answers for `projectFolders(for:)`, as in `openProject`.
    ///
    /// `notStarted` has the server's answer for each place that it just couldn't start. Those get a
    /// Tab that says so, as does any other place of the arrangement without a terminal.
    ///
    /// `unsaved` stands in for a Project that this Mac doesn't have saved
    /// (`RunningProjectLook.project`). Nothing of it is stored.
    ///
    /// Afterwards the Session is compared, on an Update, with what is shown
    /// here and not with the saved Panes and Tabs: one that isn't running
    /// wasn't closed by the user.
    func attachSession(
        id projectID: UUID,
        unsaved: Project? = nil,
        pin: String,
        run: RunStatus?,
        terminals: [TerminalInfo],
        start: ProjectRunStart? = nil,
        notStarted: [String: GatewayCallError] = [:],
        folders: [String: FolderPresence],
        onServer requested: ProjectRemote? = nil,
        contentFactory: (@MainActor (PaneContentKind) -> (any PaneContentLifecycle)?)? = nil,
        canSplit: () -> Bool = { true },
        fromCli: Bool = false,
        program: ProgramOpenOrigin? = nil
    ) throws -> RunAttachResult {
        guard let project = projectStore.project(id: projectID) ?? unsaved else { throw ProjectOpenError.unknownProject(projectID) }
        // A name that only the program set must never reach a Tab's own title.
        let infos = Dictionary(terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let slots = run.map { run in
            run.slots.map { slot in
                // The title of a place without a terminal is the Project's.
                guard slot.state != .empty, slot.terminal.flatMap({ infos[$0] }) == nil else { return slot }
                var slot = slot
                slot.title = nil
                return slot
            }
        } ?? terminals.filter(\.isLive).sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .map { RunSlot(slot: $0.id, terminal: $0.id, state: .running) }

        let named = Self.remoteOverride(requested, for: project).map(project.opening(on:)) ?? project
        // One on an earlier run, or on nothing that still runs, isn't in the way.
        let showsThis = { (session: SessionRuntime) in
            Self.isFocusable(session, projectID: projectID, onServerPin: pin) && !self.showsNothingThatRuns(session, of: named)
                && (start == nil || session.run != nil) && (run == nil || session.run == nil || session.run?.runID == run?.id)
        }
        if let existing = focusProjectSession(of: project, fromCli: fromCli, program: program, where: showsThis) {
            let shown = Set(existing.tree.allPanes.flatMap(\.tabs).compactMap { $0.remote?.terminalID })
            let running = slots.filter { $0.visible && ![.exited, .lost, .empty].contains($0.state) }.compactMap(\.terminal)
            return .focused(existing, withoutTab: running.filter { !shown.contains($0) })
        }
        guard let target = projectWindow(for: program) else { throw ProjectOpenError.noWindow }

        let onServer = Self.remoteOverride(requested, for: project)
        let effective = named
        let presence = { (path: String) in folders[path] ?? .noAnswer }
        let openTarget = try projectOpenTarget(for: effective, presence: presence)
        guard case .remote(let server, _, _) = openTarget, server.pin == pin, let remote = effective.remote else { return .opensElsewhere }

        var saved: SavedRunTabs?
        var cachedDigests: Set<String> = []
        if let start {
            // In another folder than now, the saved folders aren't those that the Tabs are in.
            let isAsStarted = start.layout.isSameDefinition(as: project.layout) && start.definition.project.folder == remote.rootPath
            var layout = start.layout
            if isAsStarted, !project.tabImages.isEmpty {
                let resolved = resolveTabImages(of: project)
                if resolved.project.layout.isSameDefinition(as: layout) { layout = resolved.project.layout }
                cachedDigests = resolved.cachedDigests
            }
            saved = SavedRunTabs(layout: layout, origins: start.definition.origins, isStored: isAsStarted)
        }
        let arrangement = run?.arrangement.flatMap(RunArrangement.init(decoding:))
            ?? start.map { RunArrangement.initial(for: $0.definition, layout: $0.layout) }
        let origins = arrangement?.origins ?? [:]
        // Only a saved Project has looks. The Tabs of a start sent here have theirs from `saved`.
        var looks: ProjectLayout?
        if start == nil, run != nil, !origins.isEmpty, let stored = projectStore.project(id: projectID) {
            looks = stored.layout
            if !stored.tabImages.isEmpty {
                let resolved = resolveTabImages(of: stored)
                if resolved.project.layout.isSameDefinition(as: stored.layout) { looks = resolved.project.layout }
                cachedDigests = resolved.cachedDigests
            }
        }
        var plan = RunAttachPlan.make(slots: slots, terminals: terminals, arrangement: arrangement, savedLayout: project.layout, notStarted: Set(notStarted.keys))
        let slotFolders = Dictionary(slots.compactMap { slot in RemoteCreateRule.nonEmpty(slot.folder).map { (slot.slot, $0) } }, uniquingKeysWith: { first, _ in first })
        let commands = Dictionary(slots.map { ($0.slot, $0.command) }, uniquingKeysWith: { first, _ in first })

        /// What tells whether a saved Tab is still the one that `tab` was started from.
        func known(_ tab: RunAttachPlan.Tab, in layout: ProjectLayout) -> RunSavedLook.Tab {
            RunSavedLook.Tab(
                slot: tab.slot, pane: tab.pane, command: commands[tab.slot] ?? nil,
                folder: slotFolders[tab.slot].flatMap { folder in run.flatMap { RunSavedLook.relativeFolder(folder, in: $0.snapshot.folder) } },
                name: layout.panes[tab.pane].tabs[tab.tab].title)
        }

        let projectBackgrounds = self.projectBackgrounds
        var tabProblem: BackgroundImageState?
        func build(_ layout: ProjectLayout) throws -> (opened: Project, tree: SplitTree, placesAreSaved: Bool) {
            var opened = effective
            opened.layout = Self.dressed(layout, plan: plan, saved: saved, commands: commands, stored: project.layout)
            if let looks {
                opened.layout = RunSavedLook(plan.tabs.map { known($0, in: layout) }, origins: origins, saved: looks).dressing(opened.layout)
            }
            // Hidden in the arrangement, so perhaps not by this Mac's user.
            if start == nil, layout.panes.contains(where: \.isHidden) { opened.paneListExpanded = true }
            let placesAreSaved = saved?.places(plan, in: opened.layout) ?? false
            let tabs = Dictionary(plan.tabs.map { (PlannedPlace(pane: $0.pane, tab: $0.tab), $0) }, uniquingKeysWith: { first, _ in first })
            let tree = try ProjectTreeBuilder.build(
                project: opened,
                contentFactory: contentFactory,
                isSessionSelected: program == nil && target.isWindowVisible,
                flags: featureFlags,
                presence: presence,
                checkBackground: { value in
                    let checked = projectBackgrounds.checked(value)
                    if tabProblem == nil { tabProblem = checked.problem }
                    return checked.settings
                },
                target: openTarget,
                remoteViews: projectRemoteViews(for: openTarget),
                runTab: { [self] pane, index in
                    guard let tab = tabs[PlannedPlace(pane: pane, tab: index)] else {
                        preconditionFailure("the plan's layout has a Tab that the plan doesn't")
                    }
                    let info = tab.terminalID.flatMap { infos[$0] }
                    var spec = remoteTabSpecFactory(server, tab.terminalID.map { .runMember(terminalID: $0) } ?? .runSlot(tab.slot, notStarted[tab.slot]))
                    spec.knownFolder = info?.workingDirectory
                        ?? saved?.tab(ofSlot: tab.slot).map { remote.directory($0.workingDirectory) }
                        ?? (tab.terminalID == nil ? slotFolders[tab.slot] : nil)
                    if info != nil {
                        spec.knownDescription = info?.description
                        if spec.controls == nil { spec.controls = remoteControl }
                        return spec
                    }
                    return stampingRemoteControl(spec)
                },
                placesAreSaved: placesAreSaved,
                canSplit: canSplit)
            return (opened, tree, placesAreSaved)
        }
        guard let layout = plan.layout else { return .nothingToShow(plan.notShown) }
        guard mayShowForProgram(layout, program) else { throw ProjectOpenError.cancelled }
        var built = try build(layout)
        var tabs = Self.tabsByKey(built.tree)
        // Then a place in the layout names another Pane, or none is left for a
        // terminal. One Pane needs no Split, so it always shows them all.
        if built.tree.allPanes.count != layout.paneCount || !plan.tabs.allSatisfy({ tabs[$0.key] != nil }) {
            logger.error("run: a Split failed; showing \(plan.tabs.count, privacy: .public) terminals in one Pane")
            for pane in built.tree.allPanes {
                pane.content?.tearDown()
                for tab in pane.tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
            }
            plan.putInOnePane()
            built = try build(plan.layout ?? layout)
            tabs = Self.tabsByKey(built.tree)
        }
        for planned in plan.tabs {
            guard let tab = tabs[planned.key] else {
                preconditionFailure("a terminal of the plan has no Tab")
            }
            if run != nil { tab.runSlot = planned.slot }
            if planned.ended != nil { tab.remoteBridge?.noteFoundOver() }
            tab.isAddedToRun = !built.placesAreSaved && saved?.tab(ofSlot: planned.slot) == nil
                && Self.wasAdded(planned.slot, info: planned.terminalID.flatMap { infos[$0] }, command: commands[planned.slot] ?? nil, origins: origins)
            tab.startupCommandRecord = built.placesAreSaved ? .sure : .unsure
        }

        let session = makeProjectSession(
            of: project, opened: built.opened, cachedDigests: cachedDigests, tree: built.tree, tabProblem: tabProblem,
            openTarget: openTarget, onServer: onServer, in: target, fromCli: fromCli, program: program)
        // Once it is saved here, it can open somewhere else.
        if projectStore.project(id: projectID) == nil { session.remoteOverride = remote }
        session.showsWhatRuns = true
        session.runPlace = SessionRunPlace(pin: pin, folder: run.flatMap { RemoteCreateRule.nonEmpty($0.snapshot.folder) } ?? remote.rootPath)
        if let run { session.run = SessionRun(pin: pin, projectID: projectID, runID: run.id) }
        if let home = homeOfRun(session) { session.remoteHome = home }
        if let run = session.run { noteStartedAgain(run) }
        for tab in tabs.values {
            guard let terminalID = tab.remote?.terminalID else { continue }
            wireRegistry(tab, spec: RemoteTabSpec(server: server, request: .runMember(terminalID: terminalID)))
        }
        if !built.placesAreSaved {
            var base = project
            base.layout = shownLayout(of: session, opened: built.opened, project: project)
            base.paneListExpanded = session.isPaneListExpanded
            // Another Mac writes the place of a new Tab a moment after the Tab is there.
            if start == nil, run?.wasRearranged(arrangement) == true || (run != nil && tabs.values.contains(where: \.isAddedToRun)) {
                // One that isn't saved here can still arrive, and nobody could tell then.
                let saved = projectStore.project(id: projectID).map { ProjectDraft.normalized($0).layout }
                if saved.map({ !ProjectDraft.normalized(built.opened).layout.isArranged(as: $0) || base.layout.hasTabsMoved(from: $0) }) ?? true {
                    session.baseIsRearranged = true
                } else if let saved, base.layout.hasSameArrangement(as: saved) {
                    // Sizes alone are never asked about, so an Update saves them.
                    base.layout.splitFractions = saved.splitFractions
                }
            }
            session.setProjectBase(base)
        }
        followArrangement(of: session)
        logger.notice("run: attached project=\(projectID, privacy: .public) tabs=\(plan.tabs.count, privacy: .public) startedHere=\(start != nil, privacy: .public)")
        return .opened(session, notShown: plan.notShown)
    }

    /// Whether the terminal at `slot` certainly isn't one of the Tabs that the
    /// Project was started with. The arrangement's `origins` say so. When they
    /// say nothing at all, one opened with ⌘T is: a single create made it, for
    /// no place of the saved Project. Never used to find the saved Tab.
    static func wasAdded(_ slot: String, info: TerminalInfo?, command: String?, origins: [String: RunArrangement.Place]) -> Bool {
        if !origins.isEmpty { return origins[slot] == nil }
        guard command == nil, let labels = info?.labels, labels[RemoteSentCreate.label] != nil else { return false }
        return labels[ProjectRunOpenState.startLabel] == nil && labels[ProjectSlotRequest.slotLabel] == nil
    }

    private struct PlannedPlace: Hashable {
        var pane: Int
        var tab: Int
    }

    /// The saved Tabs behind the slots of a start.
    private struct SavedRunTabs {
        var layout: ProjectLayout
        var origins: [ProjectRunDefinition.SlotOrigin]
        /// `layout` is still the stored one.
        var isStored: Bool

        func origin(ofSlot slot: String) -> ProjectRunDefinition.SlotOrigin? { origins.first { $0.slot == slot } }

        func tab(ofSlot slot: String) -> ProjectTab? {
            guard let origin = origin(ofSlot: slot) else { return nil }
            return layout.panes[origin.pane].tabs[origin.tab]
        }

        /// Whether every saved Tab is shown at its own place in `shown` with
        /// its terminal, and nothing else is.
        func places(_ plan: RunAttachPlan, in shown: ProjectLayout) -> Bool {
            isStored && plan.tabs.count == origins.count && shown.hasSameArrangement(as: layout) && plan.tabs.allSatisfy { tab in
                tab.terminalID != nil && origin(ofSlot: tab.slot).map { $0.pane == tab.pane && $0.tab == tab.tab } ?? false
            }
        }
    }

    /// By `RunAttachPlan.Tab.key`.
    private static func tabsByKey(_ tree: SplitTree) -> [String: TabRuntime] {
        var tabs: [String: TabRuntime] = [:]
        for pane in tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs { tabs[tab.remote?.terminalID ?? tab.remoteBridge?.startsPlace ?? ""] = tab }
        }
        return tabs
    }

    /// `layout`, the plan's, with what this Mac knows of its Tabs. A Tab of the
    /// start sent here takes everything saved for it, and its Pane the saved
    /// Pane's background. Any other has the command that the server says it was
    /// started with, spelled as `stored` has it.
    private static func dressed(
        _ layout: ProjectLayout, plan: RunAttachPlan, saved: SavedRunTabs?, commands: [String: String?], stored: ProjectLayout
    ) -> ProjectLayout {
        var panes = layout.panes
        var savedPanes: [Int: Set<Int>] = [:]
        for tab in plan.tabs {
            let shown = panes[tab.pane].tabs[tab.tab]
            if let origin = saved?.origin(ofSlot: tab.slot), var own = saved?.tab(ofSlot: tab.slot) {
                savedPanes[tab.pane, default: []].insert(origin.pane)
                // Sent cleaned; another one is a new name.
                if let title = shown.title, title != RunText.title(own.title) { own.title = title }
                panes[tab.pane].tabs[tab.tab] = own
            } else if let command = spelled(commands[tab.slot] ?? nil, asIn: stored) {
                panes[tab.pane].tabs[tab.tab].startupCommand = command
            }
        }
        for (pane, origins) in savedPanes where origins.count == 1 {
            guard let origin = origins.first, let look = saved?.layout.panes[origin] else { continue }
            (panes[pane].background, panes[pane].image) = (look.background, look.image)
        }
        var result = layout
        result.root = layout.root.withPanes(panes)
        return result
    }

    /// A slot's command as `layout` spells it, if it has it. Nil without one.
    static func spelled(_ command: String?, asIn layout: ProjectLayout) -> String? {
        func text(_ command: String) -> String { StartupCommandDelivery.lines(from: command).joined(separator: "\n") }
        guard let command = command.map(text), !command.isEmpty else { return nil }
        return layout.panes.flatMap(\.tabs).compactMap(\.startupCommand).first { text($0) == command } ?? command
    }

    /// What an Update captures from `session` as long as the user changes
    /// nothing in it. The capture itself has no backgrounds. Their images'
    /// identities are in `opened`, but not whether an image could be used: one
    /// that is missing here isn't shown, and nobody removed it.
    private func shownLayout(of session: SessionRuntime, opened: Project, project: Project) -> ProjectLayout {
        let captured = droppingStaleStartupCommands(startupCapture(of: session, for: project, links: FolderLinks()), of: session)
        var looks: [UUID: ProjectBackgroundEntry] = [:]
        for (pane, look) in zip(session.tree.allPanes, opened.layout.panes) where pane.kind == .terminal {
            looks[pane.id] = ProjectBackgroundEntry(background: pane.backgroundOverride, image: look.image)
            for (tab, look) in zip(pane.tabs, look.tabs) { looks[tab.id] = ProjectBackgroundEntry(background: tab.backgroundOverride, image: look.image) }
        }
        var layout = captured.layout
        layout.root = layout.root.mappingPanes { slot, pane in
            guard pane.kind == .terminal else { return pane }
            var pane = pane
            if let look = captured.paneIDs[slot].flatMap({ looks[$0] }) { (pane.background, pane.image) = (look.background, look.image) }
            for (index, id) in (captured.tabIDs[slot] ?? []).enumerated() {
                if let look = looks[id] { (pane.tabs[index].background, pane.tabs[index].image) = (look.background, look.image) }
            }
            return pane
        }
        return layout
    }
}
