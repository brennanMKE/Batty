// BattyCommands.swift

import AppKit
import OSLog
import SwiftUI

private struct NewWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let shortcut: KeyboardShortcut

    var body: some View {
        Button("New Window") {
            openWindow(value: AppStateStore.shared.windowIDForNewWindow())
        }
        .keyboardShortcut(shortcut)
    }
}

/// Owns `openSettings`, as `NewWindowButton` owns `openWindow`.
private struct RemoteRemedyButton: View {
    @Environment(\.openSettings) private var openSettings
    let remedy: RemoteTabRemedy
    let tabID: UUID
    let store: AppStateStore

    var body: some View {
        Button(remedy.title) {
            logger.notice("Tab → \(remedy.title, privacy: .public)")
            store.performRemoteRemedy(tabID: tabID, openSettings: { openSettings() })
        }
    }
}

/// One of the nine Session items. It reads its row in its own `body`, so a new
/// title updates the items and not `BattyCommands` (#1205).
struct SessionMenuItem: View {
    let model: MenuBarModel
    let index: Int
    let modifiers: EventModifiers
    let select: @MainActor (UUID?) -> Void

    var body: some View {
        RowMenuItem(row: BattyCommands.row(at: index, in: model.sessionRows), fallback: String(localized: "Session \(index + 1)"), index: index, modifiers: modifiers, select: select)
    }
}

/// One of the nine Tab items, as `SessionMenuItem`.
struct TabMenuItem: View {
    let model: MenuBarModel
    let index: Int
    let modifiers: EventModifiers
    let select: @MainActor (UUID?) -> Void

    var body: some View {
        RowMenuItem(row: BattyCommands.row(at: index, in: model.tabRows), fallback: String(localized: "Tab \(index + 1)"), index: index, modifiers: modifiers, select: select)
    }
}

private struct RowMenuItem: View {
    let row: MenuBarContent.Row?
    let fallback: String
    let index: Int
    let modifiers: EventModifiers
    let select: @MainActor (UUID?) -> Void

    var body: some View {
        Button {
            select(row?.id)
        } label: {
            Text(row?.title ?? fallback)
        }
        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: modifiers)
        .disabled(row == nil)
    }
}

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BattyCommands")

/// `body` and its helpers read only `snapshot`, never the rows, the store, a
/// setting or the environment: anything else they read would rebuild the menu bar while a
/// menu is open. A value a new item needs goes in `MenuBarSnapshot`. Actions
/// act on the current state, not on the snapshot.
public struct BattyCommands: Commands {
    /// The menu item's title as shown, in the running locale. Looked up when
    /// the app opens its first window itself because SwiftUI did not (#0444);
    /// the menu item is the only path to the scene's `openWindow` action while
    /// no window exists. `NewWindowButton`'s `Button("New Window")` and
    /// `ShortcutAction.newWindow.displayName` resolve the same "New Window"
    /// key in the same bundle, so the title stays localizable and the match
    /// stays language-independent.
    public static var newWindowMenuTitle: String { ShortcutAction.newWindow.displayName }

    private let model: MenuBarModel
    private let injectedStore: AppStateStore?
    /// Fixed for the process, so not in the snapshot.
    private let updatesAreConfigured: @MainActor () -> Bool

    private var snapshot: MenuBarSnapshot { model.snapshot }
    private var store: AppStateStore { injectedStore ?? .shared }

    /// What a menu action acts on: the key content window, except nil while the Project
    /// Editor, the Open Project picker or another auxiliary window (Settings,
    /// Help) is key, so a menu-routed chord does not reach the content window
    /// behind it (the picker's Cmd-N and Cmd-E are New Session and Pane >
    /// Open View > System Metrics). Also nil while a sheet or sheet-style
    /// dialog is attached to the target Window, so a chord the sheet did not
    /// consume does not act behind it, and for a shortcut pressed in a toolbar
    /// popover. Read only inside action closures.
    /// Enablement and labels come from `keyContentWindow` through the
    /// snapshot, not this: a snapshot can be made while one of those windows
    /// is key, and nothing observed changes when focus returns to the same
    /// content window (`keyContentWindowID` does not move while an auxiliary
    /// window is key), so enablement derived from this could stay disabled.
    /// The same holds for an attached sheet: `NSWindow.attachedSheet` is not
    /// observed.
    private var actionWindow: WindowRuntime? { store.menuTargetWindow() }

    /// File › New Remote Terminal, at once on `server`, and its ⌥ (Split
    /// Right) and ⌥⇧ (Split Down) alternates. Unlike the Split items
    /// (#0331), the alternates' chords ⌃⌥⌘T and ⌃⌥⇧⌘T are free, pinned by
    /// `ShortcutsStoreTests.remoteSplitAlternateChordsAreFree`.
    private func createRemoteTerminalButton(server: RemoteServerRef?, title: String, subtitle: String? = nil, keyed: Bool) -> some View {
        Button {
            guard !store.isShortcutInPopover() else { return }
            logger.notice("File → New Remote Terminal")
            store.createRemoteTerminal(on: server, in: actionWindow)
        } label: {
            Text(title)
            if let subtitle {
                Text(subtitle)
            }
        }
        .keyboardShortcut(keyed ? snapshot.shortcut(for: .createRemoteTerminal) : nil)
        .modifierKeyAlternate(.option) {
            Button(String(localized: "\(title) in Split Right", comment: "File menu: the Option alternate of New Remote Terminal; the title is New Remote Terminal or a server's short name")) {
                guard !store.isShortcutInPopover() else { return }
                logger.notice("File → New Remote Terminal in Split Right")
                store.createRemoteTerminal(on: server, placement: .split(.horizontal), in: actionWindow)
            }
        }
        .modifierKeyAlternate([.option, .shift]) {
            Button(String(localized: "\(title) in Split Down", comment: "File menu: the Option-Shift alternate of New Remote Terminal; the title is New Remote Terminal or a server's short name")) {
                guard !store.isShortcutInPopover() else { return }
                logger.notice("File → New Remote Terminal in Split Down")
                store.createRemoteTerminal(on: server, placement: .split(.vertical), in: actionWindow)
            }
        }
    }

    @ViewBuilder
    func saveSessionMenuItems(_ model: SaveSessionAsProjectMenuModel) -> some View {
        if let target = model.updateTarget {
            Button {
                SaveSessionAsProject.begin(session: actionWindow?.selectedSession, destination: .update(target.id), store: store)
            } label: {
                Label(String(localized: "Update \u{201C}\(target.name)\u{201D}\u{2026}", comment: "Projects menu: replace the stored Project's layout and Tabs with the selected Session"), systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!model.isEnabled)
            Button {
                SaveSessionAsProject.begin(session: actionWindow?.selectedSession, destination: .newProject, store: store)
            } label: {
                Label("Save Session as New Project\u{2026}", systemImage: "square.and.arrow.down")
            }
            .disabled(!model.isEnabled)
        } else {
            Button {
                SaveSessionAsProject.begin(session: actionWindow?.selectedSession, destination: .newProject, store: store)
            } label: {
                Label("Save Session as Project\u{2026}", systemImage: "square.and.arrow.down")
            }
            .disabled(!model.isEnabled)
        }
    }

    /// File › Open Project on Remote: each Project opens at once on the one
    /// server that can create, or is a submenu of servers with the Project's
    /// own first and the default marked.
    @ViewBuilder
    private func openProjectOnServerMenu(_ remote: MenuBarSnapshot.Remote) -> some View {
        if remote.servers.isEmpty {
            Button {} label: {
                Text("Open Project on Remote")
                Text("No server lets this Mac create terminals")
            }
            .disabled(true)
        } else {
            Menu {
                ForEach(remote.projects) { project in
                    let label = Label(project.name, systemImage: project.systemImage)
                    if project.servers.count == 1 {
                        Button {
                            logger.notice("File → Open Project on Remote")
                            store.openProjectOnServer(id: project.id, server: project.servers[0])
                        } label: { label }
                    } else {
                        Menu {
                            ForEach(project.servers, id: \.pin) { server in
                                Button {
                                    logger.notice("File → Open Project on Remote")
                                    store.openProjectOnServer(id: project.id, server: server)
                                } label: {
                                    Text(server.name)
                                    if server.pin == remote.defaultPin {
                                        Text("Default", comment: "File › Open Project on Remote submenu: subtitle on the default server")
                                    }
                                }
                            }
                        } label: { label }
                    }
                }
            } label: {
                Label("Open Project on Remote", systemImage: "network")
            }
            .disabled(remote.projects.isEmpty || !snapshot.hasWindow)
        }
    }

    /// File › Attach Project: what runs on the servers, by their last answers.
    /// Opening it asks nothing. One that is open here comes to the front.
    private func attachProjectMenu(_ remote: MenuBarSnapshot.Remote) -> some View {
        Menu {
            ForEach(remote.running) { item in
                Toggle(isOn: Binding(
                    get: { item.isOpen },
                    set: { _ in
                        logger.notice("File → Attach Project")
                        ProjectOpenPresenter.attach(item.id, in: store)
                    }
                )) {
                    Image(systemName: item.systemImage)
                    Text(item.name)
                    Text(item.isOn)
                }
            }
            if remote.hasMoreRunning {
                Divider()
                Button("More in Open Project\u{2026}") {
                    guard let actionWindow else { return }
                    store.presentProjectPicker(in: actionWindow)
                }
            }
        } label: {
            Label("Attach Project", systemImage: "cable.connector")
        }
        .disabled(!snapshot.hasWindow)
    }

    func layoutMenuItem(_ title: LocalizedStringKey) -> some View {
        Button {
            postToContentWindow(.battyToggleLayoutPicker)
        } label: {
            Label(title, systemImage: "rectangle.3.group")
        }
        .keyboardShortcut(snapshot.shortcut(for: .layoutPicker))
        .disabled(snapshot.paneCount != 1)
    }

    private func closeMenuItem(shownTab: UUID?) -> some View {
        let title = snapshot.closeTitle
        return Button {
            logger.info("Cmd-W action fired (Tab menu, title=\(title, privacy: .public))")
            let key = NSApp.keyWindow
            if store.closeProjectEditor(from: key) || store.closeAuxiliaryWindow(from: key) {
                return
            }
            closeFocusedTab(shownFor: shownTab, title: title, in: actionWindow)
        } label: {
            // Title reflects what this actually does (#0334): a
            // focused non-terminal pane has no Tab bar, so ⌘W closes
            // the Pane itself, not a Tab — the label must say so
            // rather than claiming "Close Tab" for a close that isn't
            // one. See `WindowRuntime.closeFocusedItemTitle`.
            Label(title, systemImage: "xmark")
        }
        .keyboardShortcut(snapshot.shortcut(for: .closeTab))
        .disabled(!snapshot.closeEnabled)
    }

    private func disconnectMenuItem(shownTab: UUID?) -> some View {
        Button {
            guard let actionWindow else { return }
            logger.notice("Tab → Disconnect")
            if !disconnectTab(shownFor: shownTab, in: actionWindow) { NSSound.beep() }
        } label: {
            Label(ShortcutAction.disconnectRemoteTab.displayName, systemImage: "xmark")
        }
    }

    func exitShellMenuItem(shownTab: UUID?) -> some View {
        Button {
            guard tabIsCurrent(shownTab, in: actionWindow) else { return }
            ExitDispatcher.sendExit(store: store)
        } label: {
            Label("Exit Shell", systemImage: "power")
        }
        .keyboardShortcut(snapshot.shortcut(for: .exitShell))
        .disabled(!snapshot.hasTab)
    }

    /// The ids are taken now, so the picker opens for the Pane that was focused
    /// when the item ran.
    var backgroundImagesMenuItem: some View {
        Button {
            guard let window = actionWindow, let pane = window.selectedSession?.focusedTerminalPane else { return }
            NotificationCenter.default.post(
                name: .battyChoosePaneBackgroundImage, object: nil,
                userInfo: [PaneBackgroundImagePicker.windowIDKey: window.id, PaneBackgroundImagePicker.paneIDKey: pane.id])
        } label: {
            Label("Background Images\u{2026}", systemImage: "photo.on.rectangle")
        }
        .disabled(!snapshot.backgroundImagesEnabled)
    }

    @ViewBuilder
    var showRemoteTerminalsMenuItem: some View {
        if snapshot.remote != nil {
            Button {
                postToContentWindow(.battyToggleRemoteTerminals)
            } label: {
                Label("Show Remote Terminals", systemImage: "network")
            }
            .keyboardShortcut(snapshot.shortcut(for: .toggleRemoteTerminals))
        }
    }

    @ViewBuilder
    func logsMenuItem(_ direction: SplitDirection) -> some View {
        if snapshot.showsLogs {
            Button {
                actionWindow?.createPane(kind: .logs, direction: direction)
            } label: {
                Label(PaneContentKind.logs.displayName, systemImage: LogsViewMenu.systemImage)
            }
            .disabled(!snapshot.hasSession)
        }
    }

    @ViewBuilder
    func storageMenuItem(_ direction: SplitDirection) -> some View {
        if snapshot.showsStorage {
            Button {
                actionWindow?.createPane(kind: .storage, direction: direction)
            } label: {
                Label(PaneContentKind.storage.displayName, systemImage: StorageViewMenu.systemImage)
            }
            .disabled(!snapshot.hasSession)
        }
    }

    @ViewBuilder
    func projectMenuItem(_ item: ProjectFileMenuModel.Item) -> some View {
        switch item {
        case .project(let id, let name, let symbol, let isOpen, let customSymbolName):
            Toggle(isOn: Binding(
                get: { isOpen },
                set: { _ in ProjectOpenPresenter.open(id: id, mode: .focusExistingOrOpen, in: store) }
            )) {
                Label(name, systemImage: ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName))
            }
            .disabled(!snapshot.hasWindow)
        case .divider:
            Divider()
        case .projects:
            Button {
                ProjectEditorWindowController.shared.show(
                    store: store,
                    selecting: ProjectFileMenuModel.editorSelection(
                        projectID: store.defaultTargetWindow()?.selectedSession?.projectID,
                        projects: store.projectStore.projects,
                        editorIsOpen: store.projectEditorIsOpen))
            } label: {
                Label("Projects\u{2026}", systemImage: "folder.badge.gearshape")
            }
        case .newProject:
            Button("New Project\u{2026}") {
                ProjectEditorWindowController.shared.show(store: store, startNewProject: true)
            }
        }
    }

    public init() {
        model = .shared
        injectedStore = nil
        updatesAreConfigured = { UpdaterController.shared.isConfigured }
    }

    /// For tests, which must not create Sparkle's updater.
    init(model: MenuBarModel, store: AppStateStore) {
        self.model = model
        injectedStore = store
        updatesAreConfigured = { false }
    }

    public var body: some Commands {
        // `CommandsBuilder` takes at most 10 items; the Group keeps this body
        // within it. Projects is the first `CommandMenu`, so it sits before
        // Session: SwiftUI puts custom menus between View and Window.
        Group {
            CommandGroup(replacing: .newItem) {
                NewWindowButton(shortcut: snapshot.shortcut(for: .newWindow))

                Divider()

                Button("New Session") {
                    switch store.newItemRoute() {
                    case .newProject:
                        logger.info("Cmd-N action fired (File → New Session): New Project in the Project Editor")
                        ProjectEditorWindowController.shared.newProjectFromMenu()
                    case .newSession(let id):
                        logger.info("Cmd-N action fired (File → New Session)")
                        if let window = store.windows.first(where: { $0.id == id }) {
                            window.addSession()
                            window.noteUserSelection()
                        }
                    case .none:
                        logger.info("Cmd-N action fired (File → New Session): no target window")
                    }
                }
                .keyboardShortcut(snapshot.shortcut(for: .newSession))
                .disabled(!snapshot.newItemEnabled)

                Divider()

                Button {
                    postToContentWindow(.battyToggleOpenQuickly)
                } label: {
                    Label("Open Quickly\u{2026}", systemImage: "bolt")
                }
                .keyboardShortcut(snapshot.shortcut(for: .openQuickly))
                .disabled(!snapshot.hasSession)

                Divider()

                Menu {
                    ForEach(snapshot.projectItems) { item in
                        projectMenuItem(item)
                    }
                } label: {
                    Label("Open Project", systemImage: "folder")
                }

                if snapshot.restartAvailable {
                    Divider()

                    Button {
                        logger.info("File → Restart")
                        HostRestart.request()
                    } label: {
                        Label("Restart", systemImage: "arrow.clockwise")
                    }
                }

                // Only with the flag, the opt-in and a paired server.
                if let remote = snapshot.remote {
                    Divider()

                    if remote.servers.count > 1 {
                        Menu {
                            ForEach(remote.servers, id: \.pin) { server in
                                createRemoteTerminalButton(
                                    server: server,
                                    title: server.name,
                                    subtitle: server.pin == remote.defaultPin
                                        ? String(localized: "Default", comment: "File › New Remote Terminal submenu: subtitle on the server chosen as default in Settings")
                                        : nil,
                                    keyed: server.pin == remote.keyedPin
                                )
                            }
                        } label: {
                            Label("New Remote Terminal", systemImage: "network")
                        }
                        .disabled(!snapshot.hasTerminalPane)
                    } else {
                        createRemoteTerminalButton(
                            server: remote.servers.first,
                            title: String(localized: "New Remote Terminal"),
                            subtitle: remote.servers.isEmpty ? String(localized: "No server lets this Mac create terminals") : nil,
                            keyed: true
                        )
                        .disabled(!snapshot.hasTerminalPane || remote.servers.isEmpty)
                    }

                    Button {
                        guard !store.isShortcutInPopover() else { return }
                        logger.notice("File → New Remote Terminal…")
                        store.presentNewRemoteTerminal(paneID: nil, in: actionWindow)
                    } label: {
                        Label("New Remote Terminal\u{2026}", systemImage: "network")
                    }
                    .keyboardShortcut(snapshot.shortcut(for: .newRemoteTerminal))
                    .disabled(!snapshot.hasTerminalPane || remote.servers.isEmpty)

                    openProjectOnServerMenu(remote)

                    if !remote.running.isEmpty { attachProjectMenu(remote) }

                    let shownTab = snapshot.focusedTabID
                    Button(ShortcutAction.endRemoteTerminal.displayName) {
                        guard let actionWindow else { return }
                        logger.notice("File → End Remote Terminal")
                        if endRemoteTerminal(shownFor: shownTab, in: actionWindow) == nil { NSSound.beep() }
                    }
                    .keyboardShortcut(snapshot.optionalShortcut(for: .endRemoteTerminal))
                    .disabled(!remote.canEnd)

                    if remote.canDetach {
                        let shownSession = snapshot.selectedSessionID
                        Button("Detach Project") { detachProject(shownFor: shownSession, in: actionWindow) }
                    }
                    if remote.canStartAgain {
                        let shownSession = snapshot.selectedSessionID
                        Button("Start Project Again") { startProjectAgain(shownFor: shownSession, in: actionWindow) }
                    }
                    if let title = remote.endProjectTitle {
                        let shownSession = snapshot.selectedSessionID
                        Button(title) { endProject(shownFor: shownSession, in: actionWindow) }
                    }
                }
            }

            CommandMenu("Projects") {
                saveSessionMenuItems(snapshot.saveSession)
            }
        }

        CommandGroup(after: .sidebar) {
            Button {
                postToContentWindow(.battyToggleSidebar)
            } label: {
                Label(
                    String(localized: "Toggle Sidebar"),
                    systemImage: "sidebar.left"
                )
            }
            .keyboardShortcut(snapshot.shortcut(for: .toggleSidebar))
            Button {
                postToContentWindow(.battyToggleSidebarStyle)
            } label: {
                Label(
                    SidebarStyle.toggleCommandTitle(current: snapshot.sidebarStyle),
                    systemImage: "sidebar.squares.left"
                )
            }
            .keyboardShortcut(snapshot.shortcut(for: .toggleSidebarStyle))
        }

        CommandMenu("Session") {
            let shownSession = snapshot.selectedSessionID
            Button {
                actionWindow?.addSession()
                actionWindow?.noteUserSelection()
            } label: {
                Label("New Session", systemImage: "plus.square")
            }
            .disabled(!snapshot.hasWindow)

            Divider()

            layoutMenuItem("Choose Layout\u{2026}")

            ReminderMenuItems(store: store, hasSession: snapshot.hasSession, hasReminder: snapshot.hasReminder, shortcut: snapshot.shortcut(for: .remindMe), mayCancel: { sessionIsCurrent(shownSession, in: actionWindow) }, target: {
                guard let window = actionWindow, let session = window.selectedSession else { return nil }
                return (window, session)
            })

            Divider()

            Button {
                postToContentWindow(.battyToggleSessionPicker)
            } label: {
                Label("Switch Session\u{2026}", systemImage: "arrow.left.arrow.right")
            }
            .keyboardShortcut(snapshot.uncontestedShortcut(for: .switchSession))
            .disabled(!snapshot.hasSession)

            ForEach(0..<9) { index in
                SessionMenuItem(
                    model: model, index: index,
                    modifiers: snapshot.cmdNumberSwitchesSessions ? .command : [.command, .option],
                    select: { Self.selectSession($0, in: actionWindow) })
            }
        }

        CommandMenu("Theme") {
            let themeName = snapshot.themeName
            let isPinned = snapshot.themeIsPinned
            Button {
                postToContentWindow(.battyToggleThemeSelector)
            } label: {
                Label("Open Theme Selector\u{2026}", systemImage: "paintbrush")
            }
            .keyboardShortcut(snapshot.shortcut(for: .themeSelector))

            Button {
                togglePin(ofTheme: themeName)
            } label: {
                Label(
                    isPinned ? String(localized: "Unpin Theme") : String(localized: "Pin Theme"),
                    systemImage: isPinned ? "pin.slash" : "pin"
                )
            }
            .disabled(themeName.isEmpty)

            Divider()

            ForEach(BattyThemeCatalog.allThemes, id: \.id) { theme in
                Button {
                    selectTheme(theme)
                } label: {
                    if theme.name == themeName {
                        Label(theme.name, systemImage: "checkmark")
                    } else {
                        Text(theme.name)
                    }
                }
            }
        }

        CommandGroup(replacing: .appInfo) {
            Button("About Batty") {
                AboutPanel.show()
            }
            Divider()
            Button("Check for Updates…") {
                UpdaterController.shared.checkForUpdates()
            }
            .disabled(!updatesAreConfigured())
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Paste") {
                PasteDispatcher.handlePasteRequest(store: store)
            }
            .keyboardShortcut("v", modifiers: .command)

            Button("Copy") {
                CopyDiagnostics.menuCopy { CopyDispatcher.handleCopyRequest(store: store) }
            }
            .keyboardShortcut("c", modifiers: .command)

            Button("Cut") {
                TextEditingResponder.send(#selector(NSText.cut(_:)))
            }
            .keyboardShortcut("x", modifiers: .command)

            Button("Select All") {
                TextEditingResponder.send(#selector(NSText.selectAll(_:)))
            }
            .keyboardShortcut("a", modifiers: .command)
        }

        CommandGroup(after: .windowArrangement) {
            Button {
                postToContentWindow(.battyToggleBellFeed)
            } label: {
                Label("Toggle Bell Feed", systemImage: "bell")
            }
            .keyboardShortcut(snapshot.shortcut(for: .toggleBellFeed))

            Button {
                guard !store.isShortcutInPopover() else { return }
                BellJumpAction.run(store: store)
            } label: {
                Label("Jump to Latest Unread Bell", systemImage: "bell.badge")
            }
            .keyboardShortcut(snapshot.shortcut(for: .jumpToLatestBell))
            .disabled(!snapshot.hasUnseenBells)

            Button {
                postToContentWindow(.battyToggleReminders)
            } label: {
                Label("Show Reminders", systemImage: "alarm")
            }
            .keyboardShortcut(snapshot.shortcut(for: .toggleReminders))

            showRemoteTerminalsMenuItem

            Button {
                store.markAllBellsSeen()
            } label: {
                Label("Mark All Bells Read", systemImage: "bell.slash")
            }
            .disabled(!snapshot.hasUnseenBells)

            Button {
                store.clearReadBells()
            } label: {
                Label("Clear Read Bells", systemImage: "trash")
            }
            .disabled(!snapshot.hasReadBells)
        }

        CommandGroup(replacing: .help) {
            BattyHelpMenuButton()
        }

        CommandMenu("Pane") {
            // #0453: the four view kinds named at the Pane menu's top level.
            // Each opens beside the focused Pane in the default direction
            // and carries the horizontal chord's badge; the Split
            // Horizontally submenu rows below deliberately omit that badge
            // so a chord is advertised on exactly one item. In a content
            // window `BattyShortcuts` takes the chord before the menu does,
            // so it never runs twice. When an auxiliary window such as
            // Settings, Help, the Project Editor or the Open Project picker
            // is key, the menu item resolves no target and does nothing:
            // the new Pane would open in a content window the user can't
            // see.
            Section("Open View") {
                Button {
                    actionWindow?.createPane(kind: .gitStatus, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.gitStatus.displayName, systemImage: "arrow.triangle.branch")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitHorizontalGitStatus))
                .disabled(!snapshot.hasSession)

                Button {
                    actionWindow?.createPane(kind: .processStatus, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.processStatus.displayName, systemImage: "list.bullet.rectangle")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitHorizontalProcessStatus))
                .disabled(!snapshot.hasSession)

                Button {
                    actionWindow?.createPane(kind: .systemMetrics, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.systemMetrics.displayName, systemImage: "gauge")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitHorizontalSystemMetrics))
                .disabled(!snapshot.hasSession)

                Button {
                    actionWindow?.createPane(kind: .lmStudioDashboard, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.lmStudioDashboard.displayName, systemImage: "cpu")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitHorizontalLMStudioDashboard))
                .disabled(!snapshot.hasSession)

                logsMenuItem(.horizontal)
                storageMenuItem(.horizontal)
            }

            Divider()

            // #0331: "Split Horizontally"/"Split Vertically" became
            // submenus, each listing Terminal first (identical to today's
            // plain action — same call, same result) followed by the four
            // typed-Pane kinds, the menu counterpart to #0315's CLI
            // `batty pane split --view <kind>`. This was originally
            // attempted as an AppKit `NSMenuItem.isAlternate` pair —
            // Option-hover swapping "Split Horizontally" for a kind
            // submenu, leaving the plain click unchanged — per the user's
            // initial request. That is not implementable cleanly: the
            // alternate mechanism requires the alternate item to share the
            // primary's key equivalent plus exactly one more modifier
            // (Option), which for `Cmd-D`/`Cmd-Shift-D` forces
            // `Cmd-Option-D`/`Cmd-Shift-Option-D` — already the live
            // bindings for "Split Full-Height Column"/"Split Full-Width
            // Row" *in this same menu* (see below). Two rows visibly
            // claiming the same chord in one open menu is exactly the
            // collision the user asked to avoid, so this uses the
            // always-visible-submenu fallback the user explicitly
            // pre-approved for this case instead. Cost: a single click on
            // "Split Horizontally"/"Split Vertically" no longer performs
            // the terminal split directly — it opens the submenu, and
            // "Terminal" is the first item. `Cmd-D`/`Cmd-Shift-D` from the
            // keyboard are unaffected either way: `BattyShortcuts`' NSEvent
            // monitor dispatches those chords directly, independent of
            // this menu's structure.
            Menu {
                Button {
                    guard let actionWindow else { return }
                    store.splitFollowingHome(in: actionWindow, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.terminal.displayName, systemImage: "rectangle.split.2x1")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitHorizontal))

                Divider()

                Button {
                    actionWindow?.createPane(kind: .gitStatus, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.gitStatus.displayName, systemImage: "arrow.triangle.branch")
                }

                Button {
                    actionWindow?.createPane(kind: .processStatus, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.processStatus.displayName, systemImage: "list.bullet.rectangle")
                }

                Button {
                    actionWindow?.createPane(kind: .systemMetrics, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.systemMetrics.displayName, systemImage: "gauge")
                }

                Button {
                    actionWindow?.createPane(kind: .lmStudioDashboard, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.lmStudioDashboard.displayName, systemImage: "cpu")
                }

                logsMenuItem(.horizontal)
                storageMenuItem(.horizontal)
            } label: {
                Label("Split Horizontally", systemImage: "rectangle.split.2x1")
            }
            .disabled(!snapshot.hasSession)

            Menu {
                Button {
                    guard let actionWindow else { return }
                    store.splitFollowingHome(in: actionWindow, direction: .vertical)
                } label: {
                    Label(PaneContentKind.terminal.displayName, systemImage: "rectangle.split.1x2")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitVertical))

                Divider()

                Button {
                    actionWindow?.createPane(kind: .gitStatus, direction: .vertical)
                } label: {
                    Label(PaneContentKind.gitStatus.displayName, systemImage: "arrow.triangle.branch")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitVerticalGitStatus))

                Button {
                    actionWindow?.createPane(kind: .processStatus, direction: .vertical)
                } label: {
                    Label(PaneContentKind.processStatus.displayName, systemImage: "list.bullet.rectangle")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitVerticalProcessStatus))

                Button {
                    actionWindow?.createPane(kind: .systemMetrics, direction: .vertical)
                } label: {
                    Label(PaneContentKind.systemMetrics.displayName, systemImage: "gauge")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitVerticalSystemMetrics))

                Button {
                    actionWindow?.createPane(kind: .lmStudioDashboard, direction: .vertical)
                } label: {
                    Label(PaneContentKind.lmStudioDashboard.displayName, systemImage: "cpu")
                }
                .keyboardShortcut(snapshot.shortcut(for: .splitVerticalLMStudioDashboard))

                logsMenuItem(.vertical)
                storageMenuItem(.vertical)
            } label: {
                Label("Split Vertically", systemImage: "rectangle.split.1x2")
            }
            .disabled(!snapshot.hasSession)

            Button {
                guard let tree = actionWindow?.selectedSession?.tree else { return }
                tree.splitFullDimension(direction: .horizontal, inheritingFrom: tree.focusedPane)
            } label: {
                Label("Split Full-Height Column", systemImage: "rectangle.split.2x1")
            }
            .keyboardShortcut(snapshot.shortcut(for: .splitFullHeightColumn))
            .disabled(!snapshot.hasSession)

            Button {
                guard let tree = actionWindow?.selectedSession?.tree else { return }
                tree.splitFullDimension(direction: .vertical, inheritingFrom: tree.focusedPane)
            } label: {
                Label("Split Full-Width Row", systemImage: "rectangle.split.1x2")
            }
            .keyboardShortcut(snapshot.shortcut(for: .splitFullWidthRow))
            .disabled(!snapshot.hasSession)

            Divider()

            layoutMenuItem("Layouts\u{2026}")

            Divider()

            Button {
                actionWindow?.focusPane(adjacent: .left)
            } label: {
                Label("Focus Pane Left", systemImage: "arrow.left")
            }
            .keyboardShortcut(snapshot.shortcut(for: .focusPaneLeft))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .right)
            } label: {
                Label("Focus Pane Right", systemImage: "arrow.right")
            }
            .keyboardShortcut(snapshot.shortcut(for: .focusPaneRight))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .up)
            } label: {
                Label("Focus Pane Above", systemImage: "arrow.up")
            }
            .keyboardShortcut(snapshot.shortcut(for: .focusPaneUp))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .down)
            } label: {
                Label("Focus Pane Below", systemImage: "arrow.down")
            }
            .keyboardShortcut(snapshot.shortcut(for: .focusPaneDown))
            .disabled(!snapshot.canFocusAdjacentPane)

            Divider()

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.left)
            } label: {
                Label("Move Split Divider Left", systemImage: "chevron.left")
            }
            .keyboardShortcut(snapshot.shortcut(for: .resizeSplitLeft))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.right)
            } label: {
                Label("Move Split Divider Right", systemImage: "chevron.right")
            }
            .keyboardShortcut(snapshot.shortcut(for: .resizeSplitRight))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.up)
            } label: {
                Label("Move Split Divider Up", systemImage: "chevron.up")
            }
            .keyboardShortcut(snapshot.shortcut(for: .resizeSplitUp))
            .disabled(!snapshot.canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.down)
            } label: {
                Label("Move Split Divider Down", systemImage: "chevron.down")
            }
            .keyboardShortcut(snapshot.shortcut(for: .resizeSplitDown))
            .disabled(!snapshot.canFocusAdjacentPane)

            Divider()

            backgroundImagesMenuItem
        }

        CommandMenu("Tab") {
            let shownTab = snapshot.focusedTabID
            // Every item in this menu resolves its target through
            // `focusedTerminalPane`, not `focusedPane` (#0315 review rounds
            // 1 and 2, finding 2): a non-terminal pane's one `TabRuntime`
            // is a structural placeholder (docs/pane-kinds.md §1's design
            // deferred, see PaneRuntime.kind's doc comment) that
            // `PaneView`'s non-terminal arm never renders — Cmd-T on a
            // focused non-terminal pane must not silently add an invisible
            // second one, and the rest of this menu must not act on the
            // first. `SessionRuntime.focusedTerminalPane` is the single
            // accessor every dispatch path (this menu, the
            // `BattyShortcuts` NSEvent monitor, the Command Palette) routes
            // through, so the gate lives in one place, not one copy per
            // path. **Close is the one deliberate exception** (#0334): a
            // non-terminal pane has no Tab to close, but it still needs a
            // ⌘W route to being closed, so that item alone targets
            // `focusedPane`/`closeFocusedItemTitle` and relabels itself
            // "Close Pane" rather than staying disabled.
            Button {
                // A Session whose Project opens on a server creates there.
                if let actionWindow, actionWindow.selectedSession?.remoteHome != nil {
                    store.newTabFollowingHome(in: actionWindow)
                } else {
                    actionWindow?.selectedSession?.focusedTerminalPane?.addTab()
                }
            } label: {
                Label("New Tab", systemImage: "plus")
            }
            .keyboardShortcut(snapshot.shortcut(for: .newTab))
            .disabled(!snapshot.hasTerminalPane)

            if snapshot.showsNewLocalTab {
                Button {
                    guard let actionWindow else { return }
                    store.newLocalTab(in: actionWindow)
                } label: {
                    Label("New Local Tab", systemImage: "laptopcomputer")
                }
                .keyboardShortcut(snapshot.optionalShortcut(for: .newLocalTab))
                .disabled(!snapshot.hasTerminalPane)
            }

            // The alternate has the close item's key and ⌥, whatever it is.
            if snapshot.disconnectItem == .closeAlternate {
                closeMenuItem(shownTab: shownTab)
                    .modifierKeyAlternate(.option) { disconnectMenuItem(shownTab: shownTab) }
            } else {
                closeMenuItem(shownTab: shownTab)
            }
            if snapshot.disconnectItem == .ownItem {
                disconnectMenuItem(shownTab: shownTab)
                    .keyboardShortcut(snapshot.uncontestedShortcut(for: .disconnectRemoteTab))
            }

            exitShellMenuItem(shownTab: shownTab)

            if let remote = snapshot.remote {
                let offers = remote.offers
                Divider()
                remoteControlItem(.takeControl, offers: offers)
                remoteControlItem(.observeOnly, offers: offers)
                Button("Try Again") {
                    guard let actionWindow else { return }
                    logger.notice("Tab → Try Again")
                    store.retryRemoteTab(in: actionWindow)
                }
                .keyboardShortcut(snapshot.optionalShortcut(for: .retryRemoteTab))
                .disabled(!offers.tryAgain)
                if let remedy = offers.remedy, let tabID = snapshot.focusedTabID {
                    RemoteRemedyButton(remedy: remedy, tabID: tabID, store: store)
                }
                if offers.restart {
                    Button(offers.restartTitle) {
                        logger.notice("Tab → Restart")
                        guard let shownTab, tabIsCurrent(shownTab, in: actionWindow) else {
                            NSSound.beep()
                            return
                        }
                        ProjectOpenPresenter.restart(tabID: shownTab, in: store)
                    }
                } else {
                    Button("Forget") {
                        guard let actionWindow else { return }
                        logger.notice("Tab → Forget")
                        guard tabIsCurrent(shownTab, in: actionWindow), store.forgetRemoteTab(in: actionWindow) != nil else {
                            NSSound.beep()
                            return
                        }
                    }
                    .keyboardShortcut(snapshot.optionalShortcut(for: .forgetRemoteTerminal))
                    .disabled(!offers.forget)
                }
                Button("Reconnect Last Remote Terminal") {
                    guard let actionWindow else { return }
                    logger.notice("Tab → Reconnect Last Remote Terminal")
                    if store.reconnectLastRemoteTerminal(in: actionWindow) == nil { NSSound.beep() }
                }
                .keyboardShortcut(snapshot.optionalShortcut(for: .reconnectLastRemoteTerminal))
                .disabled(!remote.canReconnectLast || !snapshot.hasTerminalPane)
            }

            Divider()

            Button {
                actionWindow?.selectPreviousTabInFocusedPane()
            } label: {
                Label("Show Previous Tab", systemImage: "chevron.left")
            }
            .keyboardShortcut(snapshot.shortcut(for: .previousTab))
            .disabled(!snapshot.hasSeveralTabs)

            Button {
                actionWindow?.selectNextTabInFocusedPane()
            } label: {
                Label("Show Next Tab", systemImage: "chevron.right")
            }
            .keyboardShortcut(snapshot.shortcut(for: .nextTab))
            .disabled(!snapshot.hasSeveralTabs)

            Divider()

            ForEach(0..<9) { index in
                TabMenuItem(
                    model: model, index: index,
                    modifiers: snapshot.cmdNumberSwitchesSessions ? [.command, .option] : .command,
                    select: { Self.selectTab($0, in: actionWindow) })
            }
        }
    }

    /// The toggles the content windows observe. Dropped for a shortcut pressed
    /// in a toolbar popover (`BattyShortcuts.handleInPopover` takes those that
    /// work there), and while the Project
    /// Editor or another auxiliary window is key, so they do not act on the
    /// window behind it. (Each receiver also requires its own window to be
    /// key, so with no content window key they are inert either way.)
    func postToContentWindow(_ name: Notification.Name, event: NSEvent? = NSApp?.currentEvent) {
        guard !store.isShortcutInPopover(event), !store.projectEditorIsKey, !store.auxiliaryWindowIsKey else { return }
        NotificationCenter.default.post(name: name, object: nil)
    }

    /// Listed whenever the remote gate is open; enabled only when it applies
    /// to the focused Tab.
    private func remoteControlItem(_ action: RemoteTabControl.Action, offers: RemoteTabOffers) -> some View {
        Button(offers.control == action ? offers.controlTitle ?? action.title : action.title) {
            guard let actionWindow else { return }
            store.performRemoteControl(action, in: actionWindow)
        }
        .keyboardShortcut(snapshot.optionalShortcut(for: action == .takeControl ? .takeControl : .observeOnly))
        .disabled(offers.control != action)
    }

    /// Whether an item shown for the focused Tab `shown` may act in `window`.
    /// Focus can move while a menu is open, and the menu still shows the Tab it
    /// was opened over, so an item chosen there does nothing to another Tab. A
    /// shortcut pressed with no menu open always acts on the current Tab, even
    /// when the snapshot is a turn behind.
    func tabIsCurrent(_ shown: UUID?, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) -> Bool {
        isCurrent(shown, now: MenuBarSnapshot.focusedTabID(in: window), event: event)
    }

    /// `tabIsCurrent` for an item shown for the selected Session.
    func sessionIsCurrent(_ shown: UUID?, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) -> Bool {
        isCurrent(shown, now: window?.selectedSession?.id, event: event)
    }

    private func isCurrent(_ shown: UUID?, now: UUID?, event: NSEvent?) -> Bool {
        if shown == now || model.tracking.isShortcut(event) { return true }
        logger.notice("menu item dropped: focus moved while the menu was open")
        return false
    }

    /// Nil when it doesn't apply, and the caller beeps.
    func endRemoteTerminal(shownFor tabID: UUID?, in window: WindowRuntime, event: NSEvent? = NSApp?.currentEvent) -> Task<Void, Never>? {
        guard tabIsCurrent(tabID, in: window, event: event) else { return nil }
        return store.requestEndRemoteTerminal(in: window)
    }

    func detachProject(shownFor sessionID: UUID?, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) {
        guard let window, let sessionID, sessionIsCurrent(sessionID, in: window, event: event) else { return }
        logger.notice("File → Detach Project")
        store.detachProject(sessionID: sessionID)
    }

    /// Ends nothing by itself: the server is asked, and then the user.
    func endProject(shownFor sessionID: UUID?, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) {
        guard let window, let sessionID, sessionIsCurrent(sessionID, in: window, event: event) else { return }
        logger.notice("File → End Project")
        ProjectOpenPresenter.end(sessionID: sessionID, in: store)
    }

    /// The server is asked first, and then the user when commands would run.
    func startProjectAgain(shownFor sessionID: UUID?, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) {
        guard let window, let sessionID, sessionIsCurrent(sessionID, in: window, event: event) else { return }
        logger.notice("File → Start Project Again")
        ProjectOpenPresenter.startAgain(sessionID: sessionID, in: store)
    }

    /// False when it doesn't apply, and the caller beeps.
    func disconnectTab(shownFor tabID: UUID?, in window: WindowRuntime, event: NSEvent? = NSApp?.currentEvent) -> Bool {
        guard tabIsCurrent(tabID, in: window, event: event) else { return false }
        if BattyShortcuts.isDropped(.disconnectRemoteTab, event) { return true }
        return store.disconnectRemoteTab(in: window)
    }

    /// `title` is what the item said. One that said **Disconnect** for this Tab
    /// never ends its terminal, whatever is known by now.
    func closeFocusedTab(shownFor tabID: UUID?, title: String? = nil, in window: WindowRuntime?, event: NSEvent? = NSApp?.currentEvent) {
        guard let window, tabIsCurrent(tabID, in: window, event: event), !BattyShortcuts.isDropped(.closeTab, event) else { return }
        if let tabID, title == ShortcutAction.disconnectRemoteTab.displayName, tabID == MenuBarSnapshot.focusedTabID(in: window) {
            return store.closeTab(id: tabID, asShown: .disconnects)
        }
        window.requestCloseFocusedTab()
    }

    fileprivate static func row(at index: Int, in rows: [MenuBarContent.Row]) -> MenuBarContent.Row? {
        rows.indices.contains(index) ? rows[index] : nil
    }

    /// Selects the Session the item named, wherever it is now; nothing if it
    /// closed since.
    static func selectSession(_ id: UUID?, in window: WindowRuntime?) {
        guard let window, let index = window.sessions.firstIndex(where: { $0.id == id }) else { return }
        window.selectSession(at: index)
    }

    static func selectTab(_ id: UUID?, in window: WindowRuntime?) {
        guard let window, let index = window.selectedSession?.focusedTerminalPane?.tabs.firstIndex(where: { $0.id == id }) else { return }
        window.selectTabInFocusedPane(at: index)
    }

    private func togglePin(ofTheme name: String) {
        var pinned = PinnedThemes.load()
        PinnedThemes.toggle(name, in: &pinned)
        PinnedThemes.save(pinned)
    }

    private func selectTheme(_ theme: GhosttyThemeDefinition) {
        store.setGlobalTheme(named: theme.name, isDark: NSApp.effectiveAppearance.isDark)
    }
}

private struct BattyHelpMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Batty Help") {
            HelpRequest.shared.clear()
            openWindow(id: "help")
        }
        .keyboardShortcut("?", modifiers: .command)
    }
}
