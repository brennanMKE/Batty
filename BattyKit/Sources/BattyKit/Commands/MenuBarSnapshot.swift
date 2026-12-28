// MenuBarSnapshot.swift

import AppKit
import BattyXPCCore
import SwiftUI

/// Everything the menu bar shows. `make` is the only place that reads the
/// store for it. The titles are apart from the snapshot, because a program can
/// change its title several times a second: a new one updates the item that
/// shows it and not the whole menu bar (#1205).
struct MenuBarContent: Equatable {
    /// A Session or Tab item. It acts on `id`, so rows older than the order
    /// they came from never select another one.
    struct Row: Equatable {
        let id: UUID
        let title: String
    }

    static let rowCount = 9

    var snapshot = MenuBarSnapshot()
    var sessionRows: [Row] = []
    var tabRows: [Row] = []

    static func make(store: AppStateStore, shortcuts: ShortcutsStore = .shared, isDark: Bool? = nil) -> MenuBarContent {
        let window = store.keyContentWindow
        let tabs = window?.selectedSession?.focusedTerminalPane?.tabs ?? []
        return MenuBarContent(
            snapshot: .make(store: store, shortcuts: shortcuts, isDark: isDark),
            sessionRows: (window?.sessions ?? []).prefix(rowCount).map { Row(id: $0.id, title: $0.title) },
            tabRows: tabs.prefix(rowCount).enumerated().map { index, tab in
                Row(id: tab.id, title: TabTitleFormatter.chipTitle(for: tab, fallback: String(localized: "Tab \(index + 1)")))
            })
    }
}

/// Every value the menu bar shows, except the titles in `MenuBarContent`'s
/// rows. `BattyCommands` reads nothing else, so an equal snapshot changes no
/// menu. Nothing that follows a title belongs here. The defaults describe an
/// app with no Window.
struct MenuBarSnapshot: Equatable {
    /// A Project in File › Open Project on Remote.
    struct ServerProject: Equatable, Identifiable {
        let id: UUID
        let name: String
        let systemImage: String
        /// The servers that can create, the Project's own first.
        let servers: [RemoteServerRef]
    }

    /// The remote items.
    struct Remote: Equatable {
        /// The servers that can create, in menu order.
        var servers: [RemoteServerRef] = []
        var defaultPin: String?
        /// The server New Remote Terminal's shortcut is shown on.
        var keyedPin: String?
        var projects: [ServerProject] = []
        var canEnd = false
        /// The focused Tab is remote and its terminal keeps running once it closes.
        var canDisconnect = false
        var offers = RemoteTabOffers.none
        var canReconnectLast = false
        /// File › Attach Project; it is there only with one.
        var running: [RunningProjectItem] = []
        var hasMoreRunning = false
        /// The selected Session shows a running Project.
        var canDetach = false
        /// What it showed isn't running any more, and can be started again.
        var canStartAgain = false
        /// “End Project on cameron…” for the selected Session; nil when it isn't offered.
        var endProjectTitle: String?
    }

    /// As many running Projects as the menu lists.
    static let mostRunning = 20

    /// What the items were shown for. An item chosen in an open menu acts only
    /// while these are still the focused ones (`BattyCommands.tabIsCurrent`).
    var focusedTabID: UUID?
    var selectedSessionID: UUID?
    var hasWindow = false
    var hasSession = false
    /// The focused Pane is a terminal.
    var hasTerminalPane = false
    var hasTab = false
    var hasSeveralTabs = false
    var paneCount = 0
    var newItemEnabled = false
    var closeEnabled = true
    var closeTitle = "Close Tab"
    var sidebarStyle = SidebarStyle.names
    var backgroundImagesEnabled = false
    var showsNewLocalTab = false
    var hasReminder = false
    var projectItems: [ProjectFileMenuModel.Item] = ProjectFileMenuModel.make(projects: [], openProjectIDs: []).items
    var saveSession = SaveSessionAsProjectMenuModel.make(hasSession: false, backingProject: nil)
    /// Nil unless the flag, the opt-in and a paired server are all there.
    var remote: Remote?
    var hasUnseenBells = false
    var hasReadBells = false
    /// The Theme for the current appearance, empty when none is chosen.
    var themeName = ""
    var themeIsPinned = false
    var cmdNumberSwitchesSessions = true
    var restartAvailable = false
    var showsLogs = false
    var showsStorage = false
    var bindings: [ShortcutAction: ShortcutBinding] = [:]

    var canFocusAdjacentPane: Bool { paneCount > 1 }

    func shortcut(for action: ShortcutAction) -> KeyboardShortcut {
        binding(for: action).keyboardShortcut
    }

    /// Nil while the action is unbound, the default for remote Tab actions.
    func optionalShortcut(for action: ShortcutAction) -> KeyboardShortcut? {
        let binding = binding(for: action)
        return binding.isUnbound ? nil : binding.keyboardShortcut
    }

    /// Nil also while an action earlier in the catalog has the same chord and
    /// runs instead (`BattyShortcuts.action`).
    func uncontestedShortcut(for action: ShortcutAction) -> KeyboardShortcut? {
        Self.isChordTaken(of: action, in: bindings, remoteIsOn: remote != nil) ? nil : optionalShortcut(for: action)
    }

    /// Whether an action earlier in the catalog runs on the chord of `action`.
    static func isChordTaken(of action: ShortcutAction, in bindings: [ShortcutAction: ShortcutBinding], remoteIsOn: Bool) -> Bool {
        let chord = bindings[action] ?? action.defaultBinding
        return ShortcutAction.allCases.prefix { $0 != action }.contains {
            ($0.gate == nil || remoteIsOn) && (bindings[$0] ?? $0.defaultBinding) == chord
        }
    }

    /// Tab › Disconnect.
    enum DisconnectItem: Equatable {
        case none
        /// The close item becomes it while ⌥ is held.
        case closeAlternate
        case ownItem
    }

    /// An ⌥ alternate always has its item's key and ⌥, so it can be one only
    /// while that is the shortcut. No second Disconnect that shows no key of
    /// its own beside a close item that reads the same.
    var disconnectItem: DisconnectItem {
        guard remote?.canDisconnect == true else { return .none }
        guard let shortcut = uncontestedShortcut(for: .disconnectRemoteTab) else {
            return closeTitle == ShortcutAction.disconnectRemoteTab.displayName ? .none : .ownItem
        }
        let close = self.shortcut(for: .closeTab)
        return shortcut.key == close.key && shortcut.modifiers == close.modifiers.union(.option) ? .closeAlternate : .ownItem
    }

    private func binding(for action: ShortcutAction) -> ShortcutBinding {
        bindings[action] ?? action.defaultBinding
    }

    /// The key content window's runtime, if any, is what the Session, Pane and
    /// Tab items describe (#0239, #0237). It resolves through the observed
    /// `AppStateStore.keyContentWindowID` (`keyContentWindow`), so switching
    /// key between content windows, or closing one, makes a new snapshot.
    ///
    /// Deliberately optional, not `store.windows[0]` (#0311): this can run
    /// while `windows` is briefly empty, e.g. during the last content window's
    /// own close teardown, where AppKit's `terminate:` path can spin the run
    /// loop. An unguarded `windows[0]` traps (`EXC_BREAKPOINT`) there;
    /// `AppStateStore.keyContentWindow` degrades to `nil`, and the items are
    /// disabled. The resolution lives in `AppStateStore` so it has a real unit
    /// test (`KeyContentWindowObservationTests`).
    ///
    /// Enablement never comes from `menuTargetWindow()`: see
    /// `BattyCommands.actionWindow`. Background Images… is the exception. It
    /// also reads whether an auxiliary window is key, which isn't observed, so
    /// `MenuBarModel` refreshes when a window becomes key.
    fileprivate static func make(store: AppStateStore, shortcuts: ShortcutsStore, isDark: Bool?) -> MenuBarSnapshot {
        let window = store.keyContentWindow
        let session = window?.selectedSession
        let pane = session?.focusedTerminalPane
        let tab = pane?.activeTab
        let defaults = store.preferences
        let openProjectIDs = store.openProjectIDs
        let projects = store.projectStore.projects

        var snapshot = MenuBarSnapshot()
        snapshot.focusedTabID = focusedTabID(in: window)
        snapshot.selectedSessionID = session?.id
        snapshot.hasWindow = window != nil
        snapshot.hasSession = session != nil
        snapshot.hasTerminalPane = pane != nil
        snapshot.hasTab = tab != nil
        snapshot.hasSeveralTabs = (pane?.tabs.count ?? 0) > 1
        snapshot.paneCount = session?.tree.allPanes.count ?? 0
        snapshot.newItemEnabled = store.newItemCommandEnabled
        snapshot.closeEnabled = store.closeItemIsEnabled
        snapshot.closeTitle = window?.closeFocusedItemTitle ?? "Close Tab"
        snapshot.sidebarStyle = window?.sidebarStyle ?? .names
        snapshot.backgroundImagesEnabled = pane != nil && !store.auxiliaryWindowIsKey && !store.projectEditorIsKey
        snapshot.showsNewLocalTab = session?.remoteHome != nil
        snapshot.hasReminder = session?.reminder != nil
        snapshot.projectItems = ProjectFileMenuModel.make(projects: projects, openProjectIDs: openProjectIDs).items
        snapshot.saveSession = SaveSessionAsProject.menuModel(store: store, session: session)
        snapshot.remote = remote(store: store, session: session, tab: tab, projects: projects, openProjectIDs: openProjectIDs)
        snapshot.hasUnseenBells = store.bellFeed.unseenCount > 0
        snapshot.hasReadBells = store.bellFeed.readCount > 0
        let dark = isDark ?? NSApp?.effectiveAppearance.isDark ?? true
        snapshot.themeName = defaults.string(forKey: ThemePreference.defaultsKey(isDark: dark)) ?? ""
        snapshot.themeIsPinned = PinnedThemes.contains(snapshot.themeName, in: PinnedThemes.load())
        let numberTarget = defaults.string(forKey: SettingsPreference.cmdNumberTargetKey).flatMap(CmdNumberTarget.init(rawValue:))
        snapshot.cmdNumberSwitchesSessions = (numberTarget ?? .sessions) == .sessions
        snapshot.restartAvailable = HostRestart.isAvailable(defaults: defaults)
        snapshot.showsLogs = LogsViewMenu.isVisible(flags: store.featureFlags)
        snapshot.showsStorage = StorageViewMenu.isVisible(flags: store.featureFlags)
        snapshot.bindings = shortcuts.bindings
        return snapshot
    }

    /// The focused Pane's active Tab, of any kind: a view Pane has one Tab too,
    /// so its id stands for the Pane, which Close closes.
    static func focusedTabID(in window: WindowRuntime?) -> UUID? {
        window?.selectedSession?.focusedPaneAnyKind.activeTab?.id
    }

    private static func remote(store: AppStateStore, session: SessionRuntime?, tab: TabRuntime?, projects: [Project], openProjectIDs: Set<UUID>) -> Remote? {
        let state = store.remoteMenuState()
        guard state.isVisible else { return nil }
        let creatable = RemoteTerminalsMenu.createServers(state.servers, denied: state.denied)
        let defaultPin = RemoteCreateMemory.defaultServerPin(store.preferences)
        let lastUsedPin = RemoteCreateMemory.lastServerPin(store.preferences)
        var remote = Remote()
        remote.servers = RemoteCreateRule.menuOrder(creatable, defaultPin: defaultPin, lastUsedPin: lastUsedPin)
        remote.defaultPin = defaultPin
        remote.keyedPin = RemoteCreateRule.server(
            creatable: creatable, explicit: nil, source: RemoteCreateRule.source(for: tab),
            defaultPin: defaultPin, lastUsedPin: lastUsedPin)?.pin
        remote.projects = ProjectFileMenuModel.onServerItems(projects: projects, openProjectIDs: openProjectIDs).compactMap { item in
            guard case .project(let id, let name, let symbol, _, let customSymbolName) = item else { return nil }
            return ServerProject(
                id: id, name: name,
                systemImage: ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName),
                servers: ProjectServerChoice.menuServers(
                    creatable: creatable,
                    projectPin: projects.first { $0.id == id }?.remote?.serverKeyHash,
                    defaultPin: defaultPin, lastUsedPin: lastUsedPin))
        }
        remote.canEnd = tab?.remote?.canEndRemoteTerminal == true
        remote.canDisconnect = tab?.remote?.keepsRunningOnServer == true
        remote.offers = tab.map { store.remoteTabOffers(for: $0) } ?? RemoteTabOffers.none
        remote.canReconnectLast = store.reconnectLastTarget() != nil
        let running = store.runningProjectItems()
        remote.running = Array(running.prefix(mostRunning))
        remote.hasMoreRunning = running.count > mostRunning
        remote.canDetach = session.map(store.canDetach) ?? false
        remote.canStartAgain = session.map(store.canStartAgain) ?? false
        remote.endProjectTitle = session.flatMap(store.endProjectServer).map(AppStateStore.endProjectTitle)
        return remote
    }
}
