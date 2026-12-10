// AppStateStore+RemoteTerminals.swift

import AppKit
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+RemoteTerminals")

enum NewRemoteTerminalOutcome: Equatable {
    case presented
    /// The gate is open but there is no terminal Pane or no server allows creates.
    case unavailable
    case gateClosed
}

enum RemoteCreatePlacement: Equatable {
    case tab
    case split(SplitDirection)
}

enum RemoteCreateOutcome: Equatable {
    case created(tabID: UUID)
    /// The gate is open but there is no terminal Pane or no server allows creates.
    case unavailable
    case gateClosed
}

extension AppStateStore {
    var remoteTerminalsEnabled: Bool {
        SettingsPreference.remoteTerminalsEnabled(flags: featureFlags, defaults: preferences)
    }

    /// Opens a Tab on a terminal of a paired Belfry server. The Tab appears
    /// at once, connecting; follow `tab.remote` for its terminal id and
    /// connection. Nil when the remote gate is off, or the Pane is unknown or
    /// not a terminal Pane. `inPaneID: nil` is the key Window's focused
    /// terminal Pane. Call from user-event handlers: focus moves to the Tab.
    @discardableResult
    public func openRemoteTerminal(on server: RemoteServerRef, _ request: RemoteTerminalRequest, inPaneID paneID: UUID? = nil) -> TabRuntime? {
        openRemoteTerminal(RemoteTabSpec(server: server, request: request), inPaneID: paneID)
    }

    @discardableResult
    func openRemoteTerminal(_ spec: RemoteTabSpec, inPaneID paneID: UUID? = nil) -> TabRuntime? {
        guard remoteTerminalsEnabled else { return nil }
        guard let (window, pane) = remoteTargetPane(paneID: paneID), pane.kind == .terminal else { return nil }
        window.focusPane(id: pane.id)
        guard let tab = pane.addRemoteTab(stampingRemoteControl(spec)) else { return nil }
        wireCreateRefusal(tab)
        wireDemotion(tab)
        logger.notice("opened remote tab \(tab.id, privacy: .public) on \(spec.server.logLabel, privacy: .public)")
        return tab
    }

    /// Creates a remote terminal at once, with no sheet: on `server` (nil:
    /// the folder rule's server) in `paneID` (nil: the focused terminal Pane
    /// of `window`, else of the key Window), in the folder the rule picks
    /// from `source` (nil: the Pane's active Tab). Call from user-event
    /// handlers: focus moves to the new Tab.
    @discardableResult
    func createRemoteTerminal(
        on server: RemoteServerRef? = nil,
        paneID: UUID? = nil,
        source: TabRuntime? = nil,
        placement: RemoteCreatePlacement = .tab,
        in window: WindowRuntime? = nil
    ) -> RemoteCreateOutcome {
        let state = remoteMenuState()
        guard state.isVisible else { return .gateClosed }
        guard let (_, pane) = remoteTargetPane(paneID: paneID, in: window), pane.kind == .terminal else { return .unavailable }
        let creatable = RemoteTerminalsMenu.createServers(state.servers, denied: state.denied)
        let src = RemoteCreateRule.source(for: source ?? pane.activeTab)
        let session = locate(paneID: pane.id)?.1
        let home = session?.remoteHome.map { RemoteCreateRule.ProjectHome(pin: $0.server.pin, folder: $0.folder) }
        guard let pick = RemoteCreateRule.server(
            creatable: creatable, explicit: server, source: src,
            projectPin: home?.pin,
            defaultPin: RemoteCreateMemory.defaultServerPin(preferences),
            lastUsedPin: RemoteCreateMemory.lastServerPin(preferences)
        ) else { return .unavailable }
        let folder = RemoteCreateRule.folder(
            serverPin: pick.pin, source: src, project: home,
            lastFolder: RemoteCreateMemory.lastFolder(forPin: pick.pin, defaults: preferences)
        )
        // A Tab made in a Project's Session carries the Project but no slot.
        var labels: [String: String] = [:]
        if let projectID = session?.projectID, home?.pin == pick.pin {
            labels[ProjectSlotRequest.projectLabel] = projectID.uuidString.lowercased()
        }
        let spec = remoteTabSpecFactory(pick, .create(workingDirectory: folder, command: nil, labels: labels))
        let tab: TabRuntime?
        switch placement {
        case .tab:
            tab = openRemoteTerminal(spec, inPaneID: pane.id)
        case .split(let direction):
            tab = splitRemoteTerminal(spec, from: pane.id, direction: direction)
        }
        guard let tab else { return .unavailable }
        RemoteCreateMemory.record(pin: pick.pin, folder: folder, defaults: preferences)
        logger.notice("created remote tab in pane \(pane.id, privacy: .public) (\(String(describing: placement), privacy: .public)) on \(pick.logLabel, privacy: .public)")
        return .created(tabID: tab.id)
    }

    /// ⌘T, the Tab bar's + and Tab › New Tab. In a Session whose Project
    /// opens on a server, a new terminal there; with Remote Terminals off, a
    /// local Tab; when the server can't take one, a beep and nothing.
    /// Elsewhere a local Tab, as always. `paneID` nil is the focused
    /// terminal Pane. Call from user-event handlers.
    @discardableResult
    func newTabFollowingHome(in window: WindowRuntime, paneID: UUID? = nil) -> TabRuntime? {
        guard let pane = paneID.flatMap({ locatePane(id: $0)?.1 }) ?? window.selectedSession?.focusedTerminalPane,
              pane.kind == .terminal else { return nil }
        if let home = locate(paneID: pane.id)?.1.remoteHome {
            switch createRemoteTerminal(on: home.server, paneID: pane.id, in: window) {
            case .created(let tabID):
                return pane.tabs.first { $0.id == tabID }
            case .unavailable:
                NSSound.beep()
                return nil
            case .gateClosed:
                break
            }
        }
        // The Tab bar's + names its Pane, which may not have focus yet.
        if paneID != nil { return addTab(toPaneID: pane.id, inheritingCWDFrom: pane.activeTab) }
        return pane.addTab(inheritingCWDFrom: pane.activeTab)
    }

    /// ⌘D and ⌘⇧D: in a remote-first Session the new Pane's terminal is on
    /// the server, as `newTabFollowingHome`; otherwise a local split of the
    /// focused Pane. Call from user-event handlers.
    func splitFollowingHome(in window: WindowRuntime, direction: SplitDirection) {
        guard let session = window.selectedSession else { return }
        if session.remoteHome != nil, case let pane = session.tree.focusedPane, pane.kind == .terminal {
            switch createRemoteTerminal(on: session.remoteHome?.server, paneID: pane.id, placement: .split(direction), in: window) {
            case .created:
                return
            case .unavailable:
                NSSound.beep()
                return
            case .gateClosed:
                break
            }
        }
        session.tree.splitFocusedPane(direction: direction, inheritingFrom: session.tree.focusedPane)
    }

    /// Tab › New Local Tab: a Tab on this Mac in `paneID` (nil: the focused
    /// terminal Pane of `window`), in the Project's folder here, else the
    /// home folder. Call from user-event handlers.
    @discardableResult
    func newLocalTab(in window: WindowRuntime, paneID: UUID? = nil) -> TabRuntime? {
        if let paneID {
            guard let (_, session) = locate(paneID: paneID),
                  let pane = session.tree.allPanes.first(where: { $0.id == paneID }), pane.kind == .terminal else { return nil }
            window.focusPane(id: paneID)
            return pane.addTab(workingDirectory: session.remoteHome?.localRoot ?? NSHomeDirectory())
        }
        guard let session = window.selectedSession, let pane = session.focusedTerminalPane else { return nil }
        return pane.addTab(workingDirectory: session.remoteHome?.localRoot ?? NSHomeDirectory())
    }

    /// Duplicate Tab on a remote Tab: a new terminal on the same server, in
    /// the Tab's folder, in the same Pane.
    @discardableResult
    func duplicateRemoteTab(tabID: UUID) -> RemoteCreateOutcome {
        for window in windows {
            for session in window.sessions {
                for pane in session.tree.allPanes {
                    if let tab = pane.tabs.first(where: { $0.id == tabID }), let remote = tab.remote {
                        return createRemoteTerminal(on: remote.server, paneID: pane.id, source: tab)
                    }
                }
            }
        }
        return .unavailable
    }

    func isShortcutGateOpen(_ gate: ShortcutGate) -> Bool {
        switch gate {
        case .remoteTerminals: remoteMenuState().isVisible
        }
    }

    /// Joins the Tab to the app's registry of live remote Tabs; a test's own
    /// registry wins.
    func stampingRemoteControl(_ spec: RemoteTabSpec) -> RemoteTabSpec {
        var spec = spec
        if spec.controls == nil { spec.controls = remoteControl }
        return spec
    }

    func splitRemoteTerminal(_ spec: RemoteTabSpec, from paneID: UUID, direction: SplitDirection) -> TabRuntime? {
        guard let (window, session) = locate(paneID: paneID) else { return nil }
        let tab = TabRuntime(remote: stampingRemoteControl(spec))
        let isSessionSelected = window.selectedSessionID == session.id && window.isWindowVisible
        guard let newPane = session.tree.splitPane(id: paneID, direction: direction, tabs: [tab], isSessionSelected: isSessionSelected) else { return nil }
        wireCreateRefusal(tab)
        wireDemotion(tab)
        window.focusPane(id: newPane.id)
        return tab
    }

    /// A refusal for lack of create permission drops the server from every
    /// create entry until the next reload. Set before the bridge's first
    /// main-queue hop can deliver a state.
    func wireCreateRefusal(_ tab: TabRuntime) {
        tab.remote?.onCreateRefused = { [weak self] server in
            self?.remoteServerDirectory.noteCreateRefused(pin: server.pin)
        }
    }

    /// A demotion that interrupted typing records one Bell Feed row, when
    /// the Tab is still the focused Tab of the key Window.
    func wireDemotion(_ tab: TabRuntime) {
        tab.remote?.onDemotionWhileTyping = { [weak self, weak tab] name in
            guard let self, let tab else { return }
            let title = TabTitleFormatter.chipTitle(for: tab)
            let message = if let name {
                String(localized: "\(name) took control of \u{201C}\(title)\u{201D}")
            } else {
                String(localized: "Another client took control of \u{201C}\(title)\u{201D}")
            }
            recordRemoteDemotion(tabID: tab.id, message: message)
        }
    }

    /// The device-state flag for the once-per-Mac read-only callout. Never synced.
    static let readOnlyHintShownKey = "co.sstools.Batty.remoteTerminals.readOnlyHintShown"

    /// A key, paste or drop the user aimed at a remote Tab: refused input on
    /// an observer pulses its chip, and the first one ever on this Mac shows
    /// the read-only callout. Call from user-event handlers.
    func noteRemoteInput(tabID: UUID) {
        guard remoteTerminalsEnabled, let model = remoteTabs().first(where: { $0.id == tabID })?.remote else { return }
        let defaults = preferences
        model.noteUserInput {
            guard !defaults.bool(forKey: Self.readOnlyHintShownKey) else { return false }
            defaults.set(true, forKey: Self.readOnlyHintShownKey)
            return true
        }
    }

    func remoteMenuState() -> RemoteMenuState {
        RemoteMenuState(
            flags: featureFlags,
            optIn: preferences.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey),
            servers: remoteServerDirectory.servers,
            denied: remoteServerDirectory.createDenied
        )
    }

    /// Opens the New Remote Terminal sheet for `paneID` (nil: the focused
    /// Pane of `window`, else of the key Window), prefilled with its active
    /// Tab's folder. Call from user-event handlers.
    @discardableResult
    func presentNewRemoteTerminal(paneID: UUID?, in window: WindowRuntime? = nil) -> NewRemoteTerminalOutcome {
        let state = remoteMenuState()
        guard state.isVisible else { return .gateClosed }
        guard let (window, pane) = remoteTargetPane(paneID: paneID, in: window), pane.kind == .terminal,
              !RemoteTerminalsMenu.createServers(state.servers, denied: state.denied).isEmpty
        else { return .unavailable }
        window.remoteSheet = .newTerminal(preselectedPin: nil, paneID: pane.id, folder: RemoteFolderPrefill.folder(for: pane.activeTab))
        logger.notice("presented new remote terminal sheet for pane \(pane.id, privacy: .public)")
        return .presented
    }

    /// The Tab bar's +: Option-click opens the New Remote Terminal sheet while
    /// the gate is open; otherwise a local Tab, as a plain click. Nil when a
    /// local Tab was added (or the Pane is unknown).
    @discardableResult
    func addTabFromTabBarPlus(paneID: UUID, optionHeld: Bool) -> NewRemoteTerminalOutcome? {
        if optionHeld {
            switch presentNewRemoteTerminal(paneID: paneID) {
            case .presented:
                return .presented
            case .unavailable:
                NSSound.beep()
                return .unavailable
            case .gateClosed:
                break
            }
        }
        if let window = locatePane(id: paneID)?.0 {
            newTabFollowingHome(in: window, paneID: paneID)
        }
        return nil
    }

    func remoteTargetPane(paneID: UUID?, in window: WindowRuntime? = nil) -> (WindowRuntime, PaneRuntime)? {
        if let paneID { return locatePane(id: paneID) }
        return (window ?? keyWindowOrFirstRegistered()).flatMap { window in
            window.selectedSession?.focusedTerminalPane.map { (window, $0) }
        }
    }

    /// Ends the terminal on its server (`terminate`); its exit then closes the
    /// Tab. A terminal the server no longer has closes the Tab at once.
    @discardableResult
    public func endRemoteTerminal(tabID: UUID) async -> Result<Void, GatewayCallError> {
        guard let bridge = remoteTabs().first(where: { $0.id == tabID })?.remoteBridge else {
            return .failure(.other("Not a remote Tab."))
        }
        let result = await bridge.endOnServer()
        if case .failure(.belfry(.http(404, _))) = result {
            closeTab(id: tabID)
            return .success(())
        }
        return result
    }

    /// What Start My Own needs for a remote Tab: the Tab, its Session, the
    /// Session's Project and the slot's create request, built from the
    /// Project's layout so it works on a restored Tab too. Nil unless the
    /// Tab observes a slot of its own Session's Project that another device
    /// or the server started. Read-only: the menu calls it to decide
    /// whether to show the item.
    func startMyOwnTarget(tabID: UUID) -> (tab: TabRuntime, session: SessionRuntime, project: Project, request: ProjectSlotRequest)? {
        for session in windows.flatMap(\.sessions) {
            for pane in session.tree.allPanes {
                guard let tab = pane.tabs.first(where: { $0.id == tabID }) else { continue }
                guard let observed = tab.remote?.observedSlot,
                      let projectID = session.projectID,
                      projectID.uuidString.lowercased() == observed.projectID.lowercased(),
                      let project = projectStore.project(id: projectID),
                      project.opensRemotely, let remote = project.remote,
                      let (paneIndex, tabIndex) = ProjectSlotRequest.parseSlot(observed.slot),
                      project.layout.panes.indices.contains(paneIndex),
                      project.layout.panes[paneIndex].kind == .terminal,
                      project.layout.panes[paneIndex].tabs.indices.contains(tabIndex) else { return nil }
                let folder = remote.directory(project.layout.panes[paneIndex].tabs[tabIndex].workingDirectory)
                let request = ProjectSlotRequest(projectID: projectID, paneIndex: paneIndex, tabIndex: tabIndex, workingDirectory: folder)
                return (tab, session, project, request)
            }
        }
        return nil
    }

    /// The remote Tab chip's Start My Own: this Mac's own terminal in the
    /// observed slot, typing the slot's startup command only when the trust
    /// rules would type it now without asking. Call from user-event handlers.
    /// `completion` runs on the main actor once the create answered, with
    /// whether the startup command was armed.
    func startMyOwnTerminal(tabID: UUID, completion: (@MainActor (_ created: Bool, _ armed: Bool) -> Void)? = nil) {
        guard let target = startMyOwnTarget(tabID: tabID), let bridge = target.tab.remoteBridge else {
            completion?(false, false)
            return
        }
        let (tab, session, project, request) = target
        let slot = request.labels[ProjectSlotRequest.slotLabel] ?? "-"
        logger.notice("start my own: tab \(tabID, privacy: .public) slot \(slot, privacy: .public)")
        let command = ProjectSlotRequest.parseSlot(slot).flatMap { indices in
            project.startupCommands.first { $0.paneIndex == indices.pane && $0.tabIndex == indices.tab }?.command
        }
        let runs = command != nil && ProjectStartupTrust.runsOnStartMyOwn(project, hashRunThisOpen: session.startupCommandsHashRun)
        bridge.startOwn(request) { [weak self, weak tab] terminalID in
            // After the bridge's own state hop for the create, so the model
            // already holds the new terminal and none of the old one's folder.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard terminalID != nil, runs, let command, let self, let tab, let remote = tab.remote else {
                        completion?(terminalID != nil, false)
                        return
                    }
                    let sink = self.startupInputSinkFactory?(tab) ?? TerminalViewStateInputSink(tab: tab)
                    self.armCreatedRemoteStartupCommand(command, on: tab, remote: remote, sink: sink)
                    completion?(true, true)
                }
            }
        }
    }

    public func retryRemoteTab(tabID: UUID) {
        remoteTabs().first { $0.id == tabID }?.remoteBridge?.retryNow()
    }

    /// Try Again on the focused remote Tab, only when the rule offers it.
    /// False when it doesn't apply. Call from user-event handlers.
    @discardableResult
    func retryRemoteTab(in window: WindowRuntime) -> Bool {
        guard let tab = focusedRemoteTab(in: window), remoteTabOffers(for: tab).tryAgain else { return false }
        logger.notice("try again: tab \(tab.id, privacy: .public)")
        retryRemoteTab(tabID: tab.id)
        return true
    }

    /// Every per-Tab remote action that applies to `tab`; `.none` for a local
    /// Tab or with the gate closed.
    func remoteTabOffers(for tab: TabRuntime) -> RemoteTabOffers {
        guard let remote = tab.remote else { return .none }
        let state = remoteMenuState()
        return remote.offers(gateOpen: state.isVisible, canControlOnServer: !state.denied.contains(remote.server.pin))
    }

    /// Take Control or Observe Only for `tab`, when one applies: the gate is
    /// open and the server lets this Mac control its terminals.
    func remoteControlAction(for tab: TabRuntime) -> RemoteTabControl.Action? {
        remoteTabOffers(for: tab).control
    }

    /// Forget on an ended remote Tab: removes the terminal's record from the
    /// server, then closes the Tab. A refusal keeps the Tab, its reason in
    /// the status line and the strip. Call from user-event handlers.
    @discardableResult
    func forgetRemoteTab(tabID: UUID) async -> Result<Void, GatewayCallError> {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), remoteTabOffers(for: tab).forget,
              let bridge = tab.remoteBridge else { return .failure(.other("Forget doesn't apply to this Tab.")) }
        logger.notice("forget: tab \(tabID, privacy: .public)")
        let result = await bridge.forgetOnServer()
        if case .success = result { closeTab(id: tabID) }
        return result
    }

    /// Forget on the focused remote Tab. Nil when it doesn't apply (the
    /// caller beeps); otherwise the started forget, for tests to await.
    @discardableResult
    func forgetRemoteTab(in window: WindowRuntime) -> Task<Result<Void, GatewayCallError>, Never>? {
        guard let tab = focusedRemoteTab(in: window), remoteTabOffers(for: tab).forget else { return nil }
        let tabID = tab.id
        return Task { await self.forgetRemoteTab(tabID: tabID) }
    }

    /// Open Settings… or Sign In… beside Try Again: opens Settings, where
    /// the server's pairing lives, only when the rule offers a remedy. Sign
    /// In… opens Settings too until Batty can sign in.
    @discardableResult
    func performRemoteRemedy(tabID: UUID, openSettings: @MainActor () -> Void) -> Bool {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), let remedy = remoteTabOffers(for: tab).remedy else { return false }
        logger.notice("remedy \(String(describing: remedy), privacy: .public): tab \(tabID, privacy: .public)")
        openSettings()
        return true
    }

    /// The focused terminal Pane's active Tab, when it is remote.
    func focusedRemoteTab(in window: WindowRuntime) -> TabRuntime? {
        guard let tab = window.selectedSession?.focusedTerminalPane?.activeTab, tab.isRemote else { return nil }
        return tab
    }

    /// Take Control or Observe Only on a remote Tab, only when the rule
    /// offers it. No confirmation: either is undone from the other side.
    /// False when it doesn't apply. Call from user-event handlers.
    @discardableResult
    func performRemoteControl(_ action: RemoteTabControl.Action, tabID: UUID) -> Bool {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), remoteControlAction(for: tab) == action,
              let bridge = tab.remoteBridge else { return false }
        logger.notice("\(String(describing: action), privacy: .public): tab \(tabID, privacy: .public)")
        switch action {
        case .takeControl: bridge.takeControl()
        case .observeOnly: bridge.observeOnly()
        }
        return true
    }

    @discardableResult
    func performRemoteControl(_ action: RemoteTabControl.Action, in window: WindowRuntime) -> Bool {
        guard let tab = focusedRemoteTab(in: window) else { return false }
        return performRemoteControl(action, tabID: tab.id)
    }

    /// Gives every remote Tab on one of `servers` that server's current
    /// short name; restored Tabs start with a placeholder.
    func refreshRemoteTabServerNames(_ servers: [RemoteServerRef]) {
        let names = Dictionary(servers.map { ($0.pin, $0.name) }, uniquingKeysWith: { first, _ in first })
        for tab in remoteTabs() {
            guard let model = tab.remote, let name = names[model.server.pin] else { continue }
            model.updateServerName(name)
        }
    }

    /// Restored remote Tabs follow the directory's names, restored view Panes
    /// that read a server start reading it once it is listed, and Project
    /// Sessions that open on a server re-decide their home from it. Installed
    /// only once the launch restored either, or such a Project opened.
    func followRemoteServerNames() {
        remoteServerDirectory.onServersReplaced = { [weak self] servers in
            self?.refreshRemoteTabServerNames(servers)
            self?.refreshRemoteHomes()
            self?.resolveRestoredRemoteViews(servers)
        }
        remoteServerDirectory.onLocalServerKeysChanged = { [weak self] in
            self?.refreshRemoteHomes()
        }
        refreshRemoteTabServerNames(remoteServerDirectory.servers)
        refreshRemoteHomes()
        // An empty list that hasn't loaded yet isn't "no server is paired".
        if remoteServerDirectory.hasLoaded {
            resolveRestoredRemoteViews(remoteServerDirectory.servers)
        }
    }

    func startFollowingRemoteServers() {
        guard !followsRemoteServerNames else { return }
        followsRemoteServerNames = true
        followRemoteServerNames()
        if remoteTerminalsEnabled {
            let directory = remoteServerDirectory
            localKeyProbe = Task { await directory.refreshLocalServerKeys() }
        }
    }

    /// The paired servers load after launch, so a home decided before they
    /// arrive can be wrong (a paired Mac that also has the folder resolves as
    /// the server Mac). Writes only a changed home. A home governs new
    /// terminals only: view Panes keep the source they opened with, as
    /// remote Tabs do, until Read from or reopening the Project moves them.
    func refreshRemoteHomes() {
        for session in windows.flatMap(\.sessions) {
            guard let id = session.projectID, let project = projectStore.project(id: id), project.opensRemotely else { continue }
            let home: SessionRemoteHome?
            if case .remote(let server, let root, let localRoot)? = try? projectOpenTarget(for: project) {
                home = SessionRemoteHome(server: server, folder: root, localRoot: localRoot)
            } else {
                home = nil
            }
            if session.remoteHome != home { session.remoteHome = home }
        }
    }

    /// Every open remote Tab, in every Window.
    public func remoteTabs() -> [TabRuntime] {
        windows.flatMap { window in
            window.sessions.flatMap { session in
                session.tree.allPanes.flatMap { pane in pane.tabs.filter(\.isRemote) }
            }
        }
    }
}
