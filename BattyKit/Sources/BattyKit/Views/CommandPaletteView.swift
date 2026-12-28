// CommandPaletteView.swift

import AppKit
import OSLog
import SwiftUI

extension Notification.Name {
    public static let battyToggleCommandPalette = Notification.Name("co.sstools.Batty.toggleCommandPalette")
}

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "CommandPaletteView")

struct PaletteCommand: Identifiable {
    /// Stable, content-derived id. `allCommands` is a computed property that
    /// re-runs on every body evaluation; if `id` were a fresh `UUID()` per
    /// access SwiftUI's `ForEach` would see new identities each render and
    /// the filtered output could render with stale row labels.
    let id: String
    let title: String
    let keyHint: String?
    let action: @MainActor () -> Void
}

/// Rows that come from the servers, as they were when the palette first listed
/// them. The servers push their lists, and a row that went or moved meanwhile
/// would put another one under the selection, or the pointer, that the user is
/// about to choose. Not observed, so taking them while the view is built changes
/// nothing. What a row opens is decided when it is chosen.
@MainActor
final class PaletteServerRows {
    private var attachable: [RunningProjectItem]?
    private var reconnects: [RemotePaletteReconnect]?
    private var agents: [RemotePaletteAgent]?
    private var reconnectsLast: Bool?

    func attachable(_ store: AppStateStore) -> [RunningProjectItem] {
        Self.once(&attachable) { store.runningProjectItems().filter { !$0.isOpen } }
    }

    func reconnects(_ store: AppStateStore) -> [RemotePaletteReconnect] { Self.once(&reconnects, store.remotePaletteReconnects) }

    func agents(_ store: AppStateStore) -> [RemotePaletteAgent] { Self.once(&agents, store.remotePaletteAgents) }

    func reconnectsLast(_ store: AppStateStore) -> Bool { Self.once(&reconnectsLast) { store.reconnectLastTarget() != nil } }

    private static func once<Value>(_ taken: inout Value?, _ read: () -> Value) -> Value {
        if let taken { return taken }
        let value = read()
        taken = value
        return value
    }
}

enum CommandPaletteFilter {
    /// Filters and ranks commands against `query`. A command matches when the
    /// query is a subsequence of its title. Empty query returns all commands
    /// in their original order.
    static func apply(query: String, to commands: [PaletteCommand]) -> [PaletteCommand] {
        guard !query.isEmpty else { return commands }
        let scored: [(PaletteCommand, Int)] = commands.compactMap { cmd in
            let score = FuzzyMatcher.score(query, in: cmd.title)
            return score > 0 ? (cmd, score) : nil
        }
        return scored
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
    }
}

struct CommandPaletteView: View {
    @Binding var isPresented: Bool
    let store: AppStateStore
    /// The Window showing this palette, whose own sheet is the key window
    /// meanwhile. nil resolves through `keyWindowOrFirstRegistered()`.
    var hostWindow: WindowRuntime?
    /// Defers work until this sheet has finished dismissing; nil runs it at
    /// once. Opening a Project may present the startup-command trust sheet,
    /// which may not present over a sheet that is still closing.
    var afterDismiss: ((@escaping @MainActor () -> Void) -> Void)?
    /// Called before `afterDismiss` when the work opens a sheet: keys pressed
    /// from then on are for that sheet.
    var willOpenSheet: (@MainActor () -> Void)?
    /// Presents the Open Project picker on the window hosting this palette.
    /// The row calls it directly rather than broadcasting a notification: the
    /// notification handler is gated on the key window, which is not
    /// guaranteed to be the content window while this sheet's `onDismiss`
    /// runs. nil does nothing.
    var presentProjectPicker: (@MainActor () -> Void)?
    /// Presents the picker for Open Project on Remote…; nil does nothing.
    var presentProjectPickerOnServer: (@MainActor () -> Void)?
    /// Test seam for the "Open Project: <name>" commands; nil opens through
    /// `ProjectOpenPresenter`.
    var openProject: (@MainActor (UUID, AppStateStore.ProjectOpenMode) -> Void)?
    /// Test seam for the Save Session as Project entries; nil opens the
    /// Project Editor on a captured draft.
    var saveSession: (@MainActor (SessionRuntime?, SaveSessionAsProject.Destination) -> Void)?
    /// Presents a remote-terminals sheet on the window hosting this palette.
    var presentRemoteSheet: (@MainActor (RemoteSheet) -> Void)?
    /// Test seam for the remote entries' gate; nil reads the live flag,
    /// opt-in and `RemoteServerDirectory.shared`.
    var remoteMenuState: (@MainActor () -> RemoteMenuState)?
    /// Where the rows' key hints come from; a test gives its own.
    var shortcuts: ShortcutsStore = .shared

    /// Test seam for the "Attach Project" commands; nil attaches through
    /// `ProjectOpenPresenter`.
    var attachProject: (@MainActor (ProjectRunKey) -> Void)?

    @Environment(\.openSettings) private var openSettings

    @State private var query = ""
    @State private var cursor = PickerCursor()
    @State private var serverRows = PaletteServerRows()
    /// Return can come again while the sheet closes. Not `isPresented`: inside a
    /// key handler a binding still has the value of the last update.
    @State private var isClosed = false
    @FocusState private var queryFocused: Bool

    private var targetWindow: WindowRuntime? { hostWindow ?? store.keyWindowOrFirstRegistered() }

    // Not `private` (#0316): CommandPaletteViewTests exercises the
    // no-window guard in the "Duplicate Session" action directly against
    // this list rather than re-typing the closure's body in a test.
    var allCommands: [PaletteCommand] {
        var cmds: [PaletteCommand] = []

        for action in ShortcutAction.allCases where action != .commandPalette && action.gate == nil {
            let hint = shortcuts.binding(for: action).displayString
            if action == .remindMe {
                guard let window = store.keyWindowOrFirstRegistered(), let session = window.selectedSession else { continue }
                cmds.append(PaletteCommand(
                    id: "action:\(action.rawValue)",
                    title: action.displayName,
                    keyHint: hint.isEmpty ? nil : hint,
                    action: {
                        // The bar opens as its own sheet once the palette has
                        // closed. Swapped into the palette in place, its
                        // field never took keyboard focus.
                        runAfterDismiss(opensSheet: true) { ReminderActions.openBar(for: session, in: window, store: store) }
                    }
                ))
                continue
            }
            let title = action == .toggleSidebarStyle
                ? SidebarStyle.toggleCommandTitle(current: targetWindow?.sidebarStyle ?? .names)
                : action.displayName
            cmds.append(PaletteCommand(
                id: "action:\(action.rawValue)",
                title: title,
                keyHint: hint.isEmpty ? nil : hint,
                action: { self.dispatch(action) }
            ))
        }

        // Gated, so not in the loop above: offered only where ⌘T makes
        // remote Tabs.
        if store.keyWindowOrFirstRegistered()?.selectedSession?.remoteHome != nil {
            let hint = shortcuts.binding(for: .newLocalTab).displayString
            cmds.append(PaletteCommand(
                id: "action:\(ShortcutAction.newLocalTab.rawValue)",
                title: ShortcutAction.newLocalTab.displayName,
                keyHint: hint.isEmpty ? nil : hint,
                action: { self.dispatch(.newLocalTab) }
            ))
        }

        cmds.append(PaletteCommand(
            id: "extra:duplicateSession",
            title: String(localized: "Duplicate Session"),
            keyHint: nil,
            action: {
                // No window (#0316): store.windows[0] traps; nothing to
                // duplicate into anyway, so no-op.
                guard let w = store.keyWindowOrFirstRegistered() else { return }
                if let id = w.selectedSessionID {
                    w.duplicateSession(id: id)
                    w.noteUserSelection()
                }
            }
        ))

        cmds += LogsViewMenu.paletteCommands(flags: store.featureFlags) { direction in
            store.keyWindowOrFirstRegistered()?.createPane(kind: .logs, direction: direction)
        }

        cmds += StorageViewMenu.paletteCommands(flags: store.featureFlags) { direction in
            store.keyWindowOrFirstRegistered()?.createPane(kind: .storage, direction: direction)
        }

        cmds.append(PaletteCommand(
            id: "extra:markAllBellsSeen",
            title: String(localized: "Mark All Bells Read"),
            keyHint: nil,
            action: { store.markAllBellsSeen() }
        ))

        cmds.append(PaletteCommand(
            id: "extra:clearReadBells",
            title: String(localized: "Clear Read Bells"),
            keyHint: nil,
            action: { store.clearReadBells() }
        ))

        if UpdaterController.shared.isConfigured {
            cmds.append(PaletteCommand(
                id: "extra:checkForUpdates",
                title: String(localized: "Check for Updates…"),
                keyHint: nil,
                action: { UpdaterController.shared.checkForUpdates() }
            ))
        }

        cmds.append(PaletteCommand(
            id: "extra:aboutBatty",
            title: String(localized: "About Batty"),
            keyHint: nil,
            action: { AboutPanel.show() }
        ))

        cmds.append(contentsOf: reminderCommands())

        let projectStore = store.projectStore
        cmds.append(PaletteCommand(
            id: "extra:openProjectPicker",
            title: String(localized: "Open Project\u{2026}"),
            keyHint: nil,
            action: {
                runAfterDismiss(opensSheet: true) {
                    presentProjectPicker?()
                }
            }
        ))
        if let session = store.keyWindowOrFirstRegistered()?.selectedSession {
            let backing = session.projectID.flatMap { projectStore.project(id: $0) }
            cmds.append(PaletteCommand(
                id: "extra:saveSessionAsProject",
                title: backing == nil
                    ? String(localized: "Save Session as Project\u{2026}")
                    : String(localized: "Save Session as New Project\u{2026}"),
                keyHint: nil,
                action: {
                    runAfterDismiss {
                        saveSessionAsProject(.newProject)
                    }
                }
            ))
            if let backing {
                cmds.append(PaletteCommand(
                    id: "extra:updateSessionProject",
                    title: String(localized: "Update Project: \(backing.name)"),
                    keyHint: nil,
                    action: {
                        runAfterDismiss {
                            saveSessionAsProject(.update(backing.id))
                        }
                    }
                ))
            }
        }
        for project in ProjectRecency.ranked(projectStore.projects, openProjectIDs: store.openProjectIDs) {
            cmds.append(PaletteCommand(
                id: "project:\(project.id.uuidString)",
                title: String(localized: "Open Project: \(project.name)"),
                keyHint: nil,
                action: {
                    runAfterDismiss {
                        if let openProject {
                            openProject(project.id, .focusExistingOrOpen)
                        } else {
                            ProjectOpenPresenter.open(id: project.id, mode: .focusExistingOrOpen, in: store)
                        }
                    }
                }
            ))
        }

        if !projectStore.projects.isEmpty {
            let state = remoteMenuState?() ?? .live(flags: store.featureFlags)
            if state.offersProjectOnServer {
                cmds.append(PaletteCommand(
                    id: "project.openOnServer",
                    title: String(localized: "Open Project on Remote\u{2026}"),
                    keyHint: nil,
                    action: { runAfterDismiss(opensSheet: true) { presentProjectPickerOnServer?() } }
                ))
            }
        }

        cmds.append(contentsOf: runningProjectCommands())
        cmds.append(contentsOf: remoteCommands())

        for theme in BattyThemeCatalog.allThemes {
            cmds.append(PaletteCommand(
                id: "theme:\(theme.name)",
                title: String(localized: "Theme: \(theme.name)"),
                keyHint: nil,
                action: {
                    store.setGlobalTheme(named: theme.name)
                }
            ))
        }

        return cmds
    }

    /// From the servers' last answers: opening the palette asks nothing. Each
    /// acts on the Session or Project it names.
    private func runningProjectCommands() -> [PaletteCommand] {
        var cmds: [PaletteCommand] = []
        if let session = targetWindow?.selectedSession, store.canDetach(session) {
            let id = session.id
            cmds.append(PaletteCommand(
                id: "project.detach",
                title: String(localized: "Detach Project: \(store.runningProjectName(of: session))"),
                keyHint: nil,
                // It can ask, and can close the window.
                action: { runAfterDismiss { store.detachProject(sessionID: id) } }
            ))
            if let server = store.endProjectServer(session) {
                cmds.append(PaletteCommand(
                    id: "project.end",
                    title: String(localized: "End Project: \(store.runningProjectName(of: session)) on \(server.name)\u{2026}",
                                  comment: "Command Palette: end all terminals of a Project on a server, after a question; the arguments are the Project's and the server's name"),
                    keyHint: nil,
                    action: { runAfterDismiss { ProjectOpenPresenter.end(sessionID: id, in: store) } }
                ))
            }
        }
        if let session = targetWindow?.selectedSession, store.canStartAgain(session), let pin = session.run?.pin,
           let server = store.remoteServerDirectory.servers.first(where: { $0.pin == pin }) {
            let id = session.id
            cmds.append(PaletteCommand(
                id: "project.startAgain",
                title: String(localized: "Start Project Again: \(store.runningProjectName(of: session)) on \(server.name)",
                              comment: "Command Palette: bring back all Tabs of a Project whose server restarted; the arguments are the Project's and the server's name"),
                keyHint: nil,
                action: { runAfterDismiss { ProjectOpenPresenter.startAgain(sessionID: id, in: store) } }
            ))
        }
        for item in serverRows.attachable(store) {
            cmds.append(PaletteCommand(
                id: "project.attach.\(item.id.pin).\(item.id.projectID.uuidString)",
                title: String(localized: "Attach Project: \(item.name) on \(item.server)", comment: "Command Palette: show a Project that runs on a server; the arguments are the Project's and the server's name"),
                keyHint: nil,
                action: {
                    runAfterDismiss {
                        if let attachProject { attachProject(item.id) } else { ProjectOpenPresenter.attach(item.id, in: store) }
                    }
                }
            ))
        }
        return cmds
    }

    /// Cancel Reminder while the key Window's selected Session has one
    /// pending (Remind Me… is the `.remindMe` catalog row), plus the UI-test
    /// entries that advance the frozen Reminder clock. Those exist only when
    /// a UI-test launch installed that clock (`UITestDriver.reminderClock`),
    /// never in a normal run.
    private func reminderCommands() -> [PaletteCommand] {
        var cmds: [PaletteCommand] = []
        if let session = store.keyWindowOrFirstRegistered()?.selectedSession, session.reminder != nil {
            cmds.append(PaletteCommand(
                id: "extra:remind:cancel",
                title: String(localized: "Cancel Reminder"),
                keyHint: nil,
                action: { ReminderActions.cancel(session, store: store) }
            ))
        }
        if let clock = store.reminderScheduler.manualClock {
            for (title, seconds) in Self.uiTestClockSteps {
                cmds.append(PaletteCommand(
                    id: "uitest:reminderClock:\(Int(seconds))",
                    title: title,
                    keyHint: nil,
                    action: {
                        clock.advance(by: seconds)
                    }
                ))
            }
        }
        return cmds
    }

    private func remoteCommands() -> [PaletteCommand] {
        let state = remoteMenuState?() ?? .live(flags: store.featureFlags)
        let focusedPane = store.keyWindowOrFirstRegistered()?.selectedSession?.focusedTerminalPane
        let defaultPin = RemoteCreateMemory.defaultServerPin(store.preferences)
        let keyed = RemoteCreateRule.server(
            creatable: RemoteTerminalsMenu.createServers(state.servers, denied: state.denied),
            explicit: nil,
            source: RemoteCreateRule.source(for: focusedPane?.activeTab),
            defaultPin: defaultPin,
            lastUsedPin: RemoteCreateMemory.lastServerPin(store.preferences)
        )
        let tab = focusedPane?.activeTab
        let offers = tab.map { store.remoteTabOffers(for: $0) } ?? .none
        let openSettings = openSettings
        var reconnectLast: (@MainActor () -> Void)?
        if focusedPane != nil, serverRows.reconnectsLast(store) {
            reconnectLast = {
                guard let window = store.keyWindowOrFirstRegistered() else { return }
                // The terminal may be open in another Window, which must not
                // come forward while this one's sheet is still closing.
                runAfterDismiss {
                    // Nothing is left to reconnect: the list says what is there.
                    if store.reconnectLastRemoteTerminal(in: window) == nil { WindowCommandPost.post(.battyToggleRemoteTerminals, to: window.id) }
                }
            }
        }
        return RemoteTerminalsMenu.paletteCommands(
            state: state,
            hasTerminalPane: focusedPane != nil,
            create: { server in store.createRemoteTerminal(on: server) },
            showSheet: { runAfterDismiss(opensSheet: true) { store.presentNewRemoteTerminal(paneID: nil) } },
            showList: { dispatch(.toggleRemoteTerminals) },
            listKeyHint: shortcuts.binding(for: .toggleRemoteTerminals).displayString,
            sheetKeyHint: shortcuts.binding(for: .newRemoteTerminal).displayString,
            createKeyHint: shortcuts.binding(for: .createRemoteTerminal).displayString,
            keyedPin: keyed?.pin,
            defaultPin: defaultPin,
            tab: offers,
            tabName: tab.map { TabTitleFormatter.chipTitle(for: $0) } ?? "",
            reconnectLast: reconnectLast,
            reconnectLastKeyHint: shortcuts.binding(for: .reconnectLastRemoteTerminal).displayString,
            disconnected: state.isVisible ? serverRows.reconnects(store) : [],
            reconnect: { entry in
                guard let window = store.keyWindowOrFirstRegistered() else { return }
                runAfterDismiss { store.reconnectRemoteTerminal(server: entry.server, terminalID: entry.terminalID, role: .controller, in: window) }
            },
            agents: state.isVisible ? serverRows.agents(store) : [],
            openAgent: { agent in
                guard let window = targetWindow else { return }
                runAfterDismiss {
                    // It isn't there any more: the list says what is.
                    if !store.openRemoteAgent(agent, in: window) { WindowCommandPost.post(.battyToggleRemoteTerminals, to: window.id) }
                }
            },
            keyHint: { command in
                switch command {
                case .control(let action): shortcuts.binding(for: action == .takeControl ? .takeControl : .observeOnly).displayString
                case .tryAgain: shortcuts.binding(for: .retryRemoteTab).displayString
                case .forget: shortcuts.binding(for: .forgetRemoteTerminal).displayString
                case .disconnect:
                    MenuBarSnapshot.isChordTaken(of: .disconnectRemoteTab, in: shortcuts.bindings, remoteIsOn: state.isVisible)
                        ? nil : shortcuts.binding(for: .disconnectRemoteTab).displayString
                case .end: shortcuts.binding(for: .endRemoteTerminal).displayString
                case .remedy, .restart: nil
                }
            },
            perform: { command in
                guard let tabID = tab?.id else { return }
                switch command {
                case .control(let action): store.performRemoteControl(action, tabID: tabID)
                case .tryAgain: store.retryRemoteTab(tabID: tabID)
                case .remedy: runAfterDismiss { store.performRemoteRemedy(tabID: tabID, openSettings: { openSettings() }) }
                case .forget: Task { await store.forgetRemoteTab(tabID: tabID) }
                case .restart: runAfterDismiss { ProjectOpenPresenter.restart(tabID: tabID, in: store) }
                case .disconnect: store.disconnectTab(id: tabID)
                case .end: store.requestEndRemoteTerminal(tabID: tabID)
                }
            }
        )
    }

    static let uiTestClockSteps: [(title: String, seconds: TimeInterval)] = [
        ("UI Test: Advance Reminder Clock by one minute", 60),
        ("UI Test: Advance Reminder Clock by five minutes", 5 * 60),
        ("UI Test: Advance Reminder Clock by fifteen minutes", 15 * 60),
        ("UI Test: Advance Reminder Clock by two hours", 2 * 3600),
    ]

    private func saveSessionAsProject(_ destination: SaveSessionAsProject.Destination) {
        let session = store.keyWindowOrFirstRegistered()?.selectedSession
        if let saveSession {
            saveSession(session, destination)
        } else {
            SaveSessionAsProject.begin(session: session, destination: destination, store: store)
        }
    }

    private func runAfterDismiss(opensSheet: Bool = false, _ work: @escaping @MainActor () -> Void) {
        if opensSheet { willOpenSheet?() }
        if let afterDismiss {
            afterDismiss(work)
        } else {
            work()
        }
    }

    /// For a command that opens a sheet or a popover, which can't be done over
    /// the palette's sheet.
    private func postAfterDismiss(_ name: Notification.Name, to window: WindowRuntime, opensSheet: Bool = false) {
        let windowID = window.id
        runAfterDismiss(opensSheet: opensSheet) { WindowCommandPost.post(name, to: windowID) }
    }

    private var filteredCommands: [PaletteCommand] {
        CommandPaletteFilter.apply(query: query, to: allCommands)
    }

    var body: some View {
        commandList
    }

    private var commandList: some View {
        // Snapshot once per render so the rows and the selection see the same
        // list. The key handlers read the state again.
        let commands = filteredCommands
        let selectedIndex = cursor.index(for: query, in: commands.map(\.id))
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter commands…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryFocused)
                    .onKeyPressUnlessComposing(.upArrow) { moveSelection(-1); return .handled }
                    .onKeyPressUnlessComposing(.downArrow) { moveSelection(1); return .handled }
                    .onKeyPressUnlessComposing(.return) { activateSelected(); return .handled }
                    .onKeyPressUnlessComposing(.escape) { close(); return .handled }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if commands.isEmpty {
                ContentUnavailableView(
                    "No Commands Found",
                    systemImage: "magnifyingglass",
                    description: Text("Try a different search term.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(commands.enumerated()), id: \.element.id) { idx, cmd in
                                PaletteCommandRow(command: cmd, isSelected: idx == selectedIndex)
                                    .contentShape(Rectangle())
                                    .onTapGesture { activate(cmd) }
                            }
                        }
                    }
                    .onChange(of: selectedIndex) { _, newIdx in
                        if commands.indices.contains(newIdx) {
                            withAnimation { proxy.scrollTo(commands[newIdx].id, anchor: .center) }
                        }
                    }
                }
            }

            PickerHintBar()
        }
        .frame(width: 580, height: 420)
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("command-palette.root")
        .takesTypeAhead()
        .onAppear { queryFocused = true }
        .onChange(of: query) { _, query in cursor.searchChanged(to: query, first: filteredCommands.first?.id) }
    }

    private func close() {
        isClosed = true
        isPresented = false
    }

    private func moveSelection(_ delta: Int) {
        if let moved = cursor.moved(delta, in: filteredCommands.map(\.id), query: query) { cursor = moved }
    }

    /// The keys read the state again: Return can come before the update that
    /// follows the last letter, and must run what the whole search finds.
    private func activateSelected() {
        let commands = filteredCommands
        let index = cursor.index(for: query, in: commands.map(\.id))
        if commands.indices.contains(index) { activate(commands[index]) }
    }

    /// Once: Return can come again while the sheet closes, and would close a second Tab.
    private func activate(_ command: PaletteCommand) {
        guard !isClosed else { return }
        close()
        command.action()
    }

    // Not `private` (#0316): CommandPaletteViewTests calls this directly to
    // exercise the no-window guard against production code, not a copy of it.
    func dispatch(_ action: ShortcutAction) {
        logger.info("command palette dispatching \(action.rawValue, privacy: .public)")
        // Target the hosting window's runtime for per-window actions (#0239:
        // carried over from #0237). Without one, falls back through
        // `defaultTargetWindow()`'s full policy (#0439) without a key window
        // (previews, tests). No-ops (#0316) rather than trapping when
        // windows is empty — this palette can only be showing over a real
        // content window in practice, so that state is not expected to be
        // reachable here, but guarding is cheap and the alternative is a
        // trap.
        guard let window = targetWindow else {
            logger.notice("command palette dispatch: no window available; ignoring \(action.rawValue, privacy: .public)")
            return
        }
        switch action {
        case .newSession:
            window.addSession()
            window.noteUserSelection()
        case .closeTab:
            // `requestCloseFocusedTab()` itself branches on
            // `SessionRuntime.focusedTerminalPane` (#0315 review round 2,
            // finding 2 — this dispatch was found completely ungated, the
            // same defect round 1 fixed in the menu bar and the
            // `BattyShortcuts` NSEvent monitor but missed here): closes the
            // active Tab for a `.terminal` focused pane, or the Pane
            // itself otherwise (#0334).
            window.requestCloseFocusedTab()
        case .newTab:
            store.newTabFollowingHome(in: window)
        case .splitHorizontal:
            store.splitFollowingHome(in: window, direction: .horizontal)
        case .splitVertical:
            store.splitFollowingHome(in: window, direction: .vertical)
        case .splitFullHeightColumn:
            if let tree = window.selectedSession?.tree {
                tree.splitFullDimension(direction: .horizontal, inheritingFrom: tree.focusedPane)
            }
        case .splitFullWidthRow:
            if let tree = window.selectedSession?.tree {
                tree.splitFullDimension(direction: .vertical, inheritingFrom: tree.focusedPane)
            }
        // #0331: same as the menu and NSEvent-monitor cases — no
        // terminal-vs-non-terminal gate needed, splitting works the same
        // regardless of the focused Pane's own kind.
        case .splitHorizontalGitStatus:
            window.createPane(kind: .gitStatus, direction: .horizontal)
        case .splitVerticalGitStatus:
            window.createPane(kind: .gitStatus, direction: .vertical)
        case .splitHorizontalProcessStatus:
            window.createPane(kind: .processStatus, direction: .horizontal)
        case .splitVerticalProcessStatus:
            window.createPane(kind: .processStatus, direction: .vertical)
        case .splitHorizontalLMStudioDashboard:
            window.createPane(kind: .lmStudioDashboard, direction: .horizontal)
        case .splitVerticalLMStudioDashboard:
            window.createPane(kind: .lmStudioDashboard, direction: .vertical)
        case .splitHorizontalSystemMetrics:
            window.createPane(kind: .systemMetrics, direction: .horizontal)
        case .splitVerticalSystemMetrics:
            window.createPane(kind: .systemMetrics, direction: .vertical)
        case .focusPaneLeft:
            window.focusPane(adjacent: .left)
        case .focusPaneRight:
            window.focusPane(adjacent: .right)
        case .focusPaneUp:
            window.focusPane(adjacent: .up)
        case .focusPaneDown:
            window.focusPane(adjacent: .down)
        case .previousTab:
            window.selectPreviousTabInFocusedPane()
        case .nextTab:
            window.selectNextTabInFocusedPane()
        case .toggleSidebar:
            WindowCommandPost.post(.battyToggleSidebar, to: window.id)
        case .toggleBellFeed:
            postAfterDismiss(.battyToggleBellFeed, to: window, opensSheet: true)
        case .commandPalette:
            break
        case .openQuickly:
            postAfterDismiss(.battyToggleOpenQuickly, to: window, opensSheet: true)
        case .switchSession:
            postAfterDismiss(.battyToggleSessionPicker, to: window, opensSheet: true)
        case .layoutPicker:
            postAfterDismiss(.battyToggleLayoutPicker, to: window, opensSheet: true)
        case .themeSelector:
            postAfterDismiss(.battyToggleThemeSelector, to: window, opensSheet: true)
        case .newWindow:
            AppStateStore.shared.openWindowAction?()
        case .exitShell:
            ExitDispatcher.sendExit(in: window)
        case .resizeSplitLeft:
            window.selectedSession?.tree.resizeFocusedSplit(.left)
        case .resizeSplitRight:
            window.selectedSession?.tree.resizeFocusedSplit(.right)
        case .resizeSplitUp:
            window.selectedSession?.tree.resizeFocusedSplit(.up)
        case .resizeSplitDown:
            window.selectedSession?.tree.resizeFocusedSplit(.down)
        case .remindMe:
            ReminderActions.openBar(in: window, store: store)
        case .toggleReminders:
            postAfterDismiss(.battyToggleReminders, to: window, opensSheet: true)
        case .toggleRemoteTerminals:
            postAfterDismiss(.battyToggleRemoteTerminals, to: window, opensSheet: true)
        case .toggleSidebarStyle:
            WindowCommandPost.post(.battyToggleSidebarStyle, to: window.id)
        case .jumpToLatestBell:
            runAfterDismiss { BellJumpAction.run(store: store) }
        case .newRemoteTerminal:
            // Gated actions get no catalog entry; `remoteCommands()` offers it.
            runAfterDismiss(opensSheet: true) { store.presentNewRemoteTerminal(paneID: nil, in: window) }
        case .createRemoteTerminal:
            store.createRemoteTerminal(in: window)
        case .newLocalTab:
            store.newLocalTab(in: window)
        case .takeControl:
            store.performRemoteControl(.takeControl, in: window)
        case .observeOnly:
            store.performRemoteControl(.observeOnly, in: window)
        case .retryRemoteTab:
            store.retryRemoteTab(in: window)
        case .forgetRemoteTerminal:
            store.forgetRemoteTab(in: window)
        case .endRemoteTerminal:
            store.requestEndRemoteTerminal(in: window)
        case .disconnectRemoteTab:
            store.disconnectRemoteTab(in: window)
        case .reconnectLastRemoteTerminal:
            runAfterDismiss { store.reconnectLastRemoteTerminal(in: window) }
        }
    }
}

private struct PaletteCommandRow: View {
    let command: PaletteCommand
    let isSelected: Bool

    var body: some View {
        HStack {
            Text(command.title)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let hint = command.keyHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
    }
}
