// BattyCommands.swift

import AppKit
import OSLog
import SwiftUI

private struct NewWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let shortcuts: ShortcutsStore

    var body: some View {
        Button("New Window") {
            openWindow(value: AppStateStore.shared.windowIDForNewWindow())
        }
        .keyboardShortcut(shortcuts.keyboardShortcut(for: .newWindow))
    }
}

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "BattyCommands")

public struct BattyCommands: Commands {
    /// The menu item's title as shown, in the running locale. Looked up when
    /// the app opens its first window itself because SwiftUI did not (#0444);
    /// the menu item is the only path to the scene's `openWindow` action while
    /// no window exists. `NewWindowButton`'s `Button("New Window")` and
    /// `ShortcutAction.newWindow.displayName` resolve the same "New Window"
    /// key in the same bundle, so the title stays localizable and the match
    /// stays language-independent.
    public static var newWindowMenuTitle: String { ShortcutAction.newWindow.displayName }

    @AppStorage(ThemePreference.darkDefaultsKey) private var darkThemeName: String = ""
    @AppStorage(ThemePreference.lightDefaultsKey) private var lightThemeName: String = ""
    @AppStorage(SettingsPreference.cmdNumberTargetKey) private var cmdNumberTarget: String = SettingsPreference.defaultCmdNumberTarget
    /// #0696: File › Restart shows only with this opt-in and `FeatureFlags.ptyHost`.
    @AppStorage(SettingsPreference.keepTerminalsRunningKey) private var keepTerminalsRunning = false
    @AppStorage(SettingsPreference.remoteTerminalsEnabledKey) private var remoteTerminalsOptIn = false
    @AppStorage(NewRemoteTerminalModel.lastServerPinKey) private var lastRemoteServerPin = ""
    @AppStorage(RemoteCreateMemory.defaultServerPinKey) private var defaultRemoteServerPin = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings

    /// The theme name for whichever appearance is currently active.
    private var activeThemeName: String {
        colorScheme == .dark ? darkThemeName : lightThemeName
    }

    private var store: AppStateStore { AppStateStore.shared }
    private var remoteDirectory: RemoteServerDirectory { RemoteServerDirectory.shared }
    private var shortcuts: ShortcutsStore { ShortcutsStore.shared }
    /// The key content window's runtime, if any. Menu commands that operate
    /// on sessions, panes, or tabs target this runtime instead of windows[0]
    /// (#0239: carried over from #0237). Resolves through the observed
    /// `AppStateStore.keyContentWindowID` (`keyContentWindow`), so switching
    /// key between content windows, or closing one, re-runs this body.
    ///
    /// Deliberately optional, not `store.windows[0]` (#0311): this `Commands`
    /// body can be re-evaluated by SwiftUI while `windows` is briefly empty —
    /// e.g. during the last content window's own close teardown, where
    /// AppKit's `terminate:` path can spin the run loop and flush a pending
    /// SwiftUI transaction that re-evaluates this body mid-teardown. An
    /// unguarded `windows[0]` traps (`EXC_BREAKPOINT`) in that window;
    /// `AppStateStore.keyContentWindow` degrades to `nil` instead. Every
    /// menu item below must guard/disable on this being nil rather than
    /// force-unwrap it. The resolution lives in `AppStateStore` so it has a
    /// real unit test (`KeyContentWindowObservationTests`).
    private var keyWindow: WindowRuntime? { store.keyContentWindow }

    /// What a menu action acts on: `keyWindow`, except nil while the Project
    /// Editor, the Open Project picker or another auxiliary window (Settings,
    /// Help) is key, so a menu-routed chord does not reach the content window
    /// behind it (the picker's Cmd-N and Cmd-E are New Session and Pane >
    /// Open View > System Metrics). Also nil while a sheet or sheet-style
    /// dialog is attached to the target Window, so a chord the sheet did not
    /// consume does not act behind it. Read only inside action closures.
    /// Enablement and labels read `keyWindow`, not this: the `Commands` body
    /// can re-run while one of those windows is key, and nothing observed
    /// changes when focus returns to the same content window
    /// (`keyContentWindowID` does not move while an auxiliary window is key),
    /// so enablement derived from this could stay disabled. The same holds
    /// for an attached sheet: `NSWindow.attachedSheet` is not observed.
    private var actionWindow: WindowRuntime? { store.menuTargetWindow() }

    private var projectFileMenu: ProjectFileMenuModel {
        ProjectFileMenuModel.make(
            projects: store.projectStore.projects,
            openProjectIDs: store.openProjectIDs
        )
    }

    /// The Save Session as Project items for the key Window's selected
    /// Session. A nil Session gives disabled items.
    private var saveSessionMenu: SaveSessionAsProjectMenuModel {
        SaveSessionAsProject.menuModel(store: store, session: keyWindow?.selectedSession)
    }

    /// File › New Remote Terminal, at once on `server`, and its ⌥ (Split
    /// Right) and ⌥⇧ (Split Down) alternates. Unlike the Split items
    /// (#0331), the alternates' chords ⌃⌥⌘T and ⌃⌥⇧⌘T are free, pinned by
    /// `ShortcutsStoreTests.remoteSplitAlternateChordsAreFree`.
    private func createRemoteTerminalButton(server: RemoteServerRef?, title: String, subtitle: String? = nil, keyed: Bool) -> some View {
        Button {
            logger.notice("File → New Remote Terminal")
            store.createRemoteTerminal(on: server, in: actionWindow)
        } label: {
            Text(title)
            if let subtitle {
                Text(subtitle)
            }
        }
        .keyboardShortcut(keyed ? shortcuts.keyboardShortcut(for: .createRemoteTerminal) : nil)
        .modifierKeyAlternate(.option) {
            Button(String(localized: "\(title) in Split Right", comment: "File menu: the Option alternate of New Remote Terminal; the title is New Remote Terminal or a server's short name")) {
                logger.notice("File → New Remote Terminal in Split Right")
                store.createRemoteTerminal(on: server, placement: .split(.horizontal), in: actionWindow)
            }
        }
        .modifierKeyAlternate([.option, .shift]) {
            Button(String(localized: "\(title) in Split Down", comment: "File menu: the Option-Shift alternate of New Remote Terminal; the title is New Remote Terminal or a server's short name")) {
                logger.notice("File → New Remote Terminal in Split Down")
                store.createRemoteTerminal(on: server, placement: .split(.vertical), in: actionWindow)
            }
        }
    }

    @ViewBuilder
    private func saveSessionMenuItems(_ model: SaveSessionAsProjectMenuModel) -> some View {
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

    /// File › Open Project on Server: each Project opens at once on the one
    /// server that can create, or is a submenu of servers with the Project's
    /// own first and the default marked.
    @ViewBuilder
    private func openProjectOnServerMenu(creatable: [RemoteServerRef], defaultPin: String?) -> some View {
        let items = ProjectFileMenuModel.onServerItems(projects: store.projectStore.projects, openProjectIDs: store.openProjectIDs)
        if creatable.isEmpty {
            Button {} label: {
                Text("Open Project on Server")
                Text("No server lets this Mac create terminals")
            }
            .accessibilityIdentifier("menu.file.openProjectOnServer")
            .disabled(true)
        } else {
            Menu {
                ForEach(items) { item in
                    if case .project(let id, let name, let symbol, _, let customSymbolName) = item {
                        let label = Label(name, systemImage: ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName))
                        if creatable.count == 1 {
                            Button {
                                logger.notice("File → Open Project on Server")
                                store.openProjectOnServer(id: id, server: creatable[0])
                            } label: { label }
                        } else {
                            Menu {
                                ForEach(ProjectServerChoice.menuServers(
                                    creatable: creatable,
                                    projectPin: store.projectStore.project(id: id)?.remote?.serverKeyHash,
                                    defaultPin: defaultPin,
                                    lastUsedPin: lastRemoteServerPin
                                ), id: \.pin) { server in
                                    Button {
                                        logger.notice("File → Open Project on Server")
                                        store.openProjectOnServer(id: id, server: server)
                                    } label: {
                                        Text(server.name)
                                        if server.pin == defaultPin {
                                            Text("Default", comment: "File › Open Project on Server submenu: subtitle on the default server")
                                        }
                                    }
                                }
                            } label: { label }
                        }
                    }
                }
            } label: {
                Label("Open Project on Server", systemImage: "network")
            }
            .accessibilityIdentifier("menu.file.openProjectOnServer")
            .disabled(items.isEmpty || keyWindow == nil)
        }
    }

    @ViewBuilder
    private func projectMenuItem(_ item: ProjectFileMenuModel.Item) -> some View {
        switch item {
        case .project(let id, let name, let symbol, let isOpen, let customSymbolName):
            Toggle(isOn: Binding(
                get: { isOpen },
                set: { _ in ProjectOpenPresenter.open(id: id, mode: .focusExistingOrOpen, in: store) }
            )) {
                Label(name, systemImage: ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName))
            }
            .disabled(keyWindow == nil)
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

    public init() {}

    public var body: some Commands {
        // `CommandsBuilder` takes at most 10 items; the Group keeps this body
        // within it. Projects is the first `CommandMenu`, so it sits before
        // Session: SwiftUI puts custom menus between View and Window.
        Group {
            CommandGroup(replacing: .newItem) {
                NewWindowButton(shortcuts: shortcuts)

                Divider()

                Button("New Session") {
                    switch store.newItemRoute() {
                    case .newProject:
                        logger.info("Cmd-N action fired (File → New Session): New Project in the Project Editor")
                        ProjectEditorWindowController.shared.newProjectFromMenu()
                    case .newSession(let id):
                        logger.info("Cmd-N action fired (File → New Session)")
                        store.windows.first { $0.id == id }?.addSession()
                    case .none:
                        logger.info("Cmd-N action fired (File → New Session): no target window")
                    }
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .newSession))
                .disabled(!store.newItemCommandEnabled)

                Divider()

                Button {
                    postToContentWindow(.battyToggleOpenQuickly)
                } label: {
                    Label("Open Quickly\u{2026}", systemImage: "bolt")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .openQuickly))
                .disabled(keyWindow?.selectedSession == nil)

                Divider()

                Menu {
                    ForEach(projectFileMenu.items) { item in
                        projectMenuItem(item)
                    }
                } label: {
                    Label("Open Project", systemImage: "folder")
                }

                if HostRestart.isAvailable(flags: store.featureFlags, optIn: keepTerminalsRunning) {
                    Divider()

                    Button {
                        logger.info("File → Restart")
                        HostRestart.request()
                    } label: {
                        Label("Restart", systemImage: "arrow.clockwise")
                    }
                }

                // Only with the flag, the opt-in and a paired server.
                if RemoteTerminalsMenu.isVisible(flags: store.featureFlags, optIn: remoteTerminalsOptIn, servers: remoteDirectory.servers) {
                    let remoteTab = keyWindow?.selectedSession?.focusedTerminalPane?.activeTab
                    let creatable = RemoteTerminalsMenu.createServers(remoteDirectory.servers, denied: remoteDirectory.createDenied)
                    let defaultPin = defaultRemoteServerPin.isEmpty ? nil : defaultRemoteServerPin
                    let ordered = RemoteCreateRule.menuOrder(creatable, defaultPin: defaultPin, lastUsedPin: lastRemoteServerPin)
                    let keyed = RemoteCreateRule.server(creatable: creatable, explicit: nil, source: RemoteCreateRule.source(for: remoteTab), defaultPin: defaultPin, lastUsedPin: lastRemoteServerPin)
                    let noPane = keyWindow?.selectedSession?.focusedTerminalPane == nil
                    Divider()

                    if ordered.count > 1 {
                        Menu {
                            ForEach(ordered, id: \.pin) { server in
                                createRemoteTerminalButton(
                                    server: server,
                                    title: server.name,
                                    subtitle: server.pin == defaultPin
                                        ? String(localized: "Default", comment: "File › New Remote Terminal submenu: subtitle on the server chosen as default in Settings")
                                        : nil,
                                    keyed: server.pin == keyed?.pin
                                )
                            }
                        } label: {
                            Label("New Remote Terminal", systemImage: "network")
                        }
                        .accessibilityIdentifier("menu.file.createRemoteTerminal")
                        .disabled(noPane)
                    } else {
                        createRemoteTerminalButton(
                            server: ordered.first,
                            title: String(localized: "New Remote Terminal"),
                            subtitle: ordered.isEmpty ? String(localized: "No server lets this Mac create terminals") : nil,
                            keyed: true
                        )
                        .accessibilityIdentifier("menu.file.createRemoteTerminal")
                        .disabled(noPane || ordered.isEmpty)
                    }

                    Button {
                        logger.notice("File → New Remote Terminal…")
                        store.presentNewRemoteTerminal(paneID: nil, in: actionWindow)
                    } label: {
                        Label("New Remote Terminal\u{2026}", systemImage: "network")
                    }
                    .keyboardShortcut(shortcuts.keyboardShortcut(for: .newRemoteTerminal))
                    .accessibilityIdentifier("menu.file.newRemoteTerminal")
                    .disabled(keyWindow?.selectedSession?.focusedTerminalPane == nil
                        || RemoteTerminalsMenu.createServers(remoteDirectory.servers, denied: remoteDirectory.createDenied).isEmpty)

                    openProjectOnServerMenu(creatable: creatable, defaultPin: defaultPin)

                    Button(store.endRemoteTerminalTitle(for: remoteTab)) {
                        guard let actionWindow else { return }
                        logger.notice("File → End Remote Terminal")
                        if store.requestEndRemoteTerminal(in: actionWindow) == nil { NSSound.beep() }
                    }
                    .keyboardShortcut(optionalShortcut(for: .endRemoteTerminal))
                    .accessibilityIdentifier("menu.file.endRemoteTerminal")
                    .disabled(remoteTab?.remote?.canEndRemoteTerminal != true)
                }
            }

            CommandMenu("Projects") {
                saveSessionMenuItems(saveSessionMenu)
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
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleSidebar))
            Button {
                postToContentWindow(.battyToggleSidebarStyle)
            } label: {
                Label(
                    SidebarStyle.toggleCommandTitle(current: keyWindow?.sidebarStyle ?? .names),
                    systemImage: "sidebar.squares.left"
                )
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleSidebarStyle))
        }

        CommandMenu("Session") {
            Button {
                actionWindow?.addSession()
            } label: {
                Label("New Session", systemImage: "plus.square")
            }
            .disabled(keyWindow == nil)

            Divider()

            Button {
                postToContentWindow(.battyToggleLayoutPicker)
            } label: {
                Label("Choose Layout\u{2026}", systemImage: "rectangle.3.group")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .layoutPicker))
            .disabled(keyWindow?.selectedSession?.tree.allPanes.count != 1)

            ReminderMenuItems(store: store, session: keyWindow?.selectedSession, target: {
                guard let window = actionWindow, let session = window.selectedSession else { return nil }
                return (window, session)
            })

            Divider()

            ForEach(0..<9) { index in
                Button {
                    actionWindow?.selectSession(at: index)
                } label: {
                    Text(sessionMenuTitle(at: index))
                }
                .keyboardShortcut(
                    KeyEquivalent(Character("\(index + 1)")),
                    modifiers: cmdNumberSwitchesSessions ? .command : [.command, .option]
                )
                .disabled(!sessionExists(at: index))
            }
        }

        CommandMenu("Theme") {
            Button {
                postToContentWindow(.battyToggleThemeSelector)
            } label: {
                Label("Open Theme Selector\u{2026}", systemImage: "paintbrush")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .themeSelector))

            Button {
                togglePinCurrentTheme()
            } label: {
                Label(
                    isPinnedCurrentTheme ? String(localized: "Unpin Theme") : String(localized: "Pin Theme"),
                    systemImage: isPinnedCurrentTheme ? "pin.slash" : "pin"
                )
            }
            .disabled(activeThemeName.isEmpty)

            Divider()

            ForEach(BattyThemeCatalog.allThemes, id: \.id) { theme in
                Button {
                    selectTheme(theme)
                } label: {
                    if theme.name == activeThemeName {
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
            .disabled(!UpdaterController.shared.isConfigured)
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
                NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("x", modifiers: .command)

            Button("Select All") {
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("a", modifiers: .command)
        }

        CommandGroup(after: .windowArrangement) {
            Button {
                postToContentWindow(.battyToggleBellFeed)
            } label: {
                Label("Toggle Bell Feed", systemImage: "bell")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleBellFeed))

            Button {
                BellJumpAction.run(store: store)
            } label: {
                Label("Jump to Latest Unread Bell", systemImage: "bell.badge")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .jumpToLatestBell))
            .disabled(store.bellFeed.unseenCount == 0)

            Button {
                postToContentWindow(.battyToggleReminders)
            } label: {
                Label("Show Reminders", systemImage: "alarm")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleReminders))

            if RemoteTerminalsMenu.isVisible(flags: store.featureFlags, optIn: remoteTerminalsOptIn, servers: remoteDirectory.servers) {
                Button {
                    postToContentWindow(.battyToggleRemoteTerminals)
                } label: {
                    Label("Show Remote Terminals", systemImage: "network")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleRemoteTerminals))
                .accessibilityIdentifier("menu.window.showRemoteTerminals")
            }

            Button {
                store.markAllBellsSeen()
            } label: {
                Label("Mark All Bells Read", systemImage: "bell.slash")
            }
            .disabled(store.bellFeed.unseenCount == 0)

            Button {
                store.clearReadBells()
            } label: {
                Label("Clear Read Bells", systemImage: "trash")
            }
            .disabled(store.bellFeed.readCount == 0)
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
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitHorizontalGitStatus))
                .disabled(keyWindow?.selectedSession == nil)

                Button {
                    actionWindow?.createPane(kind: .processStatus, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.processStatus.displayName, systemImage: "list.bullet.rectangle")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitHorizontalProcessStatus))
                .disabled(keyWindow?.selectedSession == nil)

                Button {
                    actionWindow?.createPane(kind: .systemMetrics, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.systemMetrics.displayName, systemImage: "gauge")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitHorizontalSystemMetrics))
                .disabled(keyWindow?.selectedSession == nil)

                Button {
                    actionWindow?.createPane(kind: .lmStudioDashboard, direction: .horizontal)
                } label: {
                    Label(PaneContentKind.lmStudioDashboard.displayName, systemImage: "cpu")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitHorizontalLMStudioDashboard))
                .disabled(keyWindow?.selectedSession == nil)

                if LogsViewMenu.isVisible(flags: store.featureFlags) {
                    Button {
                        actionWindow?.createPane(kind: .logs, direction: .horizontal)
                    } label: {
                        Label(PaneContentKind.logs.displayName, systemImage: LogsViewMenu.systemImage)
                    }
                    .disabled(keyWindow?.selectedSession == nil)
                }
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
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitHorizontal))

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

                if LogsViewMenu.isVisible(flags: store.featureFlags) {
                    Button {
                        actionWindow?.createPane(kind: .logs, direction: .horizontal)
                    } label: {
                        Label(PaneContentKind.logs.displayName, systemImage: LogsViewMenu.systemImage)
                    }
                }
            } label: {
                Label("Split Horizontally", systemImage: "rectangle.split.2x1")
            }
            .disabled(keyWindow?.selectedSession == nil)

            Menu {
                Button {
                    guard let actionWindow else { return }
                    store.splitFollowingHome(in: actionWindow, direction: .vertical)
                } label: {
                    Label(PaneContentKind.terminal.displayName, systemImage: "rectangle.split.1x2")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitVertical))

                Divider()

                Button {
                    actionWindow?.createPane(kind: .gitStatus, direction: .vertical)
                } label: {
                    Label(PaneContentKind.gitStatus.displayName, systemImage: "arrow.triangle.branch")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitVerticalGitStatus))

                Button {
                    actionWindow?.createPane(kind: .processStatus, direction: .vertical)
                } label: {
                    Label(PaneContentKind.processStatus.displayName, systemImage: "list.bullet.rectangle")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitVerticalProcessStatus))

                Button {
                    actionWindow?.createPane(kind: .systemMetrics, direction: .vertical)
                } label: {
                    Label(PaneContentKind.systemMetrics.displayName, systemImage: "gauge")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitVerticalSystemMetrics))

                Button {
                    actionWindow?.createPane(kind: .lmStudioDashboard, direction: .vertical)
                } label: {
                    Label(PaneContentKind.lmStudioDashboard.displayName, systemImage: "cpu")
                }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitVerticalLMStudioDashboard))

                if LogsViewMenu.isVisible(flags: store.featureFlags) {
                    Button {
                        actionWindow?.createPane(kind: .logs, direction: .vertical)
                    } label: {
                        Label(PaneContentKind.logs.displayName, systemImage: LogsViewMenu.systemImage)
                    }
                }
            } label: {
                Label("Split Vertically", systemImage: "rectangle.split.1x2")
            }
            .disabled(keyWindow?.selectedSession == nil)

            Button {
                guard let tree = actionWindow?.selectedSession?.tree else { return }
                tree.splitFullDimension(direction: .horizontal, inheritingFrom: tree.focusedPane)
            } label: {
                Label("Split Full-Height Column", systemImage: "rectangle.split.2x1")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitFullHeightColumn))
            .disabled(keyWindow?.selectedSession == nil)

            Button {
                guard let tree = actionWindow?.selectedSession?.tree else { return }
                tree.splitFullDimension(direction: .vertical, inheritingFrom: tree.focusedPane)
            } label: {
                Label("Split Full-Width Row", systemImage: "rectangle.split.1x2")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .splitFullWidthRow))
            .disabled(keyWindow?.selectedSession == nil)

            Divider()

            Button {
                postToContentWindow(.battyToggleLayoutPicker)
            } label: {
                Label("Layouts\u{2026}", systemImage: "rectangle.3.group")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .layoutPicker))
            .disabled(keyWindow?.selectedSession?.tree.allPanes.count != 1)

            Divider()

            Button {
                actionWindow?.focusPane(adjacent: .left)
            } label: {
                Label("Focus Pane Left", systemImage: "arrow.left")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .focusPaneLeft))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .right)
            } label: {
                Label("Focus Pane Right", systemImage: "arrow.right")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .focusPaneRight))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .up)
            } label: {
                Label("Focus Pane Above", systemImage: "arrow.up")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .focusPaneUp))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.focusPane(adjacent: .down)
            } label: {
                Label("Focus Pane Below", systemImage: "arrow.down")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .focusPaneDown))
            .disabled(!canFocusAdjacentPane)

            Divider()

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.left)
            } label: {
                Label("Move Split Divider Left", systemImage: "chevron.left")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .resizeSplitLeft))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.right)
            } label: {
                Label("Move Split Divider Right", systemImage: "chevron.right")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .resizeSplitRight))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.up)
            } label: {
                Label("Move Split Divider Up", systemImage: "chevron.up")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .resizeSplitUp))
            .disabled(!canFocusAdjacentPane)

            Button {
                actionWindow?.selectedSession?.tree.resizeFocusedSplit(.down)
            } label: {
                Label("Move Split Divider Down", systemImage: "chevron.down")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .resizeSplitDown))
            .disabled(!canFocusAdjacentPane)

            Divider()

            // The ids are taken now, so the picker opens for the Pane that
            // was focused when the item ran.
            Button {
                guard let window = actionWindow, let pane = window.selectedSession?.focusedTerminalPane else { return }
                NotificationCenter.default.post(
                    name: .battyChoosePaneBackgroundImage, object: nil,
                    userInfo: [PaneBackgroundImagePicker.windowIDKey: window.id, PaneBackgroundImagePicker.paneIDKey: pane.id])
            } label: {
                Label("Background Images\u{2026}", systemImage: "photo.on.rectangle")
            }
            .disabled(focusedTerminalPane == nil || store.auxiliaryWindowIsKey || store.projectEditorIsKey)
        }

        CommandMenu("Tab") {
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
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .newTab))
            .disabled(focusedTerminalPane == nil)

            if keyWindow?.selectedSession?.remoteHome != nil {
                let localBinding = shortcuts.binding(for: .newLocalTab)
                Button {
                    guard let actionWindow else { return }
                    store.newLocalTab(in: actionWindow)
                } label: {
                    Label("New Local Tab", systemImage: "laptopcomputer")
                }
                .keyboardShortcut(localBinding.isUnbound ? nil : localBinding.keyboardShortcut)
                .disabled(focusedTerminalPane == nil)
                .accessibilityIdentifier("menu.tab.newLocalTab")
            }

            Button {
                let title = keyWindow?.closeFocusedItemTitle ?? "Close Tab"
                logger.info("Cmd-W action fired (Tab menu, title=\(title, privacy: .public))")
                let key = NSApp.keyWindow
                if store.closeProjectEditor(from: key) || store.closeAuxiliaryWindow(from: key) {
                    return
                }
                actionWindow?.requestCloseFocusedTab()
            } label: {
                // Title reflects what this actually does (#0334): a
                // focused non-terminal pane has no Tab bar, so ⌘W closes
                // the Pane itself, not a Tab — the label must say so
                // rather than claiming "Close Tab" for a close that isn't
                // one. See `WindowRuntime.closeFocusedItemTitle`.
                Label(keyWindow?.closeFocusedItemTitle ?? "Close Tab", systemImage: "xmark")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .closeTab))
            .disabled(!store.closeItemIsEnabled)

            Button {
                ExitDispatcher.sendExit(store: store)
            } label: {
                Label("Exit Shell", systemImage: "power")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .exitShell))
            .disabled(focusedTerminalPane?.activeTab == nil)

            if RemoteTerminalsMenu.isVisible(flags: store.featureFlags, optIn: remoteTerminalsOptIn, servers: remoteDirectory.servers) {
                let focusedTab = focusedTerminalPane?.activeTab
                let offers = focusedTab.map { store.remoteTabOffers(for: $0) } ?? .none
                Divider()
                remoteControlItem(.takeControl, offers: offers, identifier: "menu.tab.takeControl")
                remoteControlItem(.observeOnly, offers: offers, identifier: "menu.tab.observeOnly")
                Button("Try Again") {
                    guard let actionWindow else { return }
                    logger.notice("Tab → Try Again")
                    store.retryRemoteTab(in: actionWindow)
                }
                .keyboardShortcut(optionalShortcut(for: .retryRemoteTab))
                .disabled(!offers.tryAgain)
                .accessibilityIdentifier("menu.tab.tryAgain")
                if let remedy = offers.remedy, let tabID = focusedTab?.id {
                    Button(remedy.title) {
                        logger.notice("Tab → \(remedy.title, privacy: .public)")
                        store.performRemoteRemedy(tabID: tabID, openSettings: { openSettings() })
                    }
                    .accessibilityIdentifier("menu.tab.remedy")
                }
                Button("Forget") {
                    guard let actionWindow else { return }
                    logger.notice("Tab → Forget")
                    if store.forgetRemoteTab(in: actionWindow) == nil { NSSound.beep() }
                }
                .keyboardShortcut(optionalShortcut(for: .forgetRemoteTerminal))
                .disabled(!offers.forget)
                .accessibilityIdentifier("menu.tab.forget")
                Button("Reconnect Last Remote Terminal") {
                    guard let actionWindow else { return }
                    logger.notice("Tab → Reconnect Last Remote Terminal")
                    if store.reconnectLastRemoteTerminal(in: actionWindow) == nil { NSSound.beep() }
                }
                .keyboardShortcut(optionalShortcut(for: .reconnectLastRemoteTerminal))
                .disabled(store.reconnectLastTarget() == nil || focusedTerminalPane == nil)
                .accessibilityIdentifier("menu.tab.reconnectLast")
            }

            Divider()

            Button {
                actionWindow?.selectPreviousTabInFocusedPane()
            } label: {
                Label("Show Previous Tab", systemImage: "chevron.left")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .previousTab))
            .disabled((focusedTerminalPane?.tabs.count ?? 0) < 2)

            Button {
                actionWindow?.selectNextTabInFocusedPane()
            } label: {
                Label("Show Next Tab", systemImage: "chevron.right")
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .nextTab))
            .disabled((focusedTerminalPane?.tabs.count ?? 0) < 2)

            Divider()

            ForEach(0..<9) { index in
                Button {
                    actionWindow?.selectTabInFocusedPane(at: index)
                } label: {
                    Text(tabMenuTitle(at: index))
                }
                .keyboardShortcut(
                    KeyEquivalent(Character("\(index + 1)")),
                    modifiers: cmdNumberSwitchesSessions ? [.command, .option] : .command
                )
                .disabled(!tabExists(at: index))
            }
        }
    }

    /// The toggles the content windows observe. Dropped while the Project
    /// Editor or another auxiliary window is key, so they do not act on the
    /// window behind it. (Each receiver also requires its own window to be
    /// key, so with no content window key they are inert either way.)
    private func postToContentWindow(_ name: Notification.Name) {
        guard !store.projectEditorIsKey, !store.auxiliaryWindowIsKey else { return }
        NotificationCenter.default.post(name: name, object: nil)
    }

    /// Listed whenever the remote gate is open; enabled only when it applies
    /// to the focused Tab.
    private func remoteControlItem(_ action: RemoteTabControl.Action, offers: RemoteTabOffers, identifier: String) -> some View {
        Button(offers.control == action ? offers.controlTitle ?? action.title : action.title) {
            guard let actionWindow else { return }
            store.performRemoteControl(action, in: actionWindow)
        }
        .keyboardShortcut(optionalShortcut(for: action == .takeControl ? .takeControl : .observeOnly))
        .disabled(offers.control != action)
        .accessibilityIdentifier(identifier)
    }

    /// Nil while the action is unbound, the default for remote Tab actions.
    private func optionalShortcut(for action: ShortcutAction) -> KeyboardShortcut? {
        let binding = shortcuts.binding(for: action)
        return binding.isUnbound ? nil : binding.keyboardShortcut
    }

    private var cmdNumberSwitchesSessions: Bool {
        (CmdNumberTarget(rawValue: cmdNumberTarget) ?? .sessions) == .sessions
    }

    private var focusedTerminalPane: PaneRuntime? {
        keyWindow?.selectedSession?.focusedTerminalPane
    }

    private var canFocusAdjacentPane: Bool {
        guard let session = keyWindow?.selectedSession else { return false }
        return session.tree.allPanes.count > 1
    }

    private func sessionMenuTitle(at index: Int) -> String {
        guard let keyWindow, keyWindow.sessions.indices.contains(index) else {
            return String(localized: "Session \(index + 1)")
        }
        return keyWindow.sessions[index].title
    }

    private func sessionExists(at index: Int) -> Bool {
        keyWindow?.sessions.indices.contains(index) ?? false
    }

    private func tabMenuTitle(at index: Int) -> String {
        let fallback = String(localized: "Tab \(index + 1)")
        guard let pane = focusedTerminalPane, pane.tabs.indices.contains(index) else {
            return fallback
        }
        return TabTitleFormatter.chipTitle(for: pane.tabs[index], fallback: fallback)
    }

    private func tabExists(at index: Int) -> Bool {
        focusedTerminalPane?.tabs.indices.contains(index) ?? false
    }

    private var isPinnedCurrentTheme: Bool {
        let pinned = PinnedThemes.load()
        return PinnedThemes.contains(activeThemeName, in: pinned)
    }

    private func togglePinCurrentTheme() {
        var pinned = PinnedThemes.load()
        PinnedThemes.toggle(activeThemeName, in: &pinned)
        PinnedThemes.save(pinned)
    }

    private func selectTheme(_ theme: GhosttyThemeDefinition) {
        store.setGlobalTheme(named: theme.name, isDark: colorScheme == .dark)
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
