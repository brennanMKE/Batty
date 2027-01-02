// AppStateStore+RemoteTerminals.swift

import AppKit
import BattyChannelCore
import BelfryProtocol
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

/// A remote Tab closed in this launch, for Reconnect Last Remote Terminal.
public struct ClosedRemoteTab: Equatable, Sendable {
    public var server: RemoteServerRef
    public var terminalID: String
    public var role: TerminalRole
    /// A terminal of a running Project, which another Mac may have started.
    var isRunMember = false
}

enum RemoteCreateOutcome: Equatable {
    case created(tabID: UUID)
    /// The server needs a recent sign-in first: the sign-in sheet shows, and the create runs
    /// once the user has signed in.
    case signingIn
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
    func openRemoteTerminal(_ spec: RemoteTabSpec, inPaneID paneID: UUID? = nil, at index: Int? = nil) -> TabRuntime? {
        guard remoteTerminalsEnabled else { return nil }
        guard let (window, pane) = remoteTargetPane(paneID: paneID), pane.kind == .terminal else { return nil }
        window.focusPane(id: pane.id)
        guard let tab = pane.addRemoteTab(stampingRemoteControl(spec), at: index) else { return nil }
        wireCreateRefusal(tab)
        wireRegistry(tab, spec: spec)
        wireDemotion(tab)
        wireProgramRequests(tab)
        // A reconnect can put the Tab first in its Session.
        if let session = window.sessions.first(where: { $0.tree.allPanes.contains { $0 === pane } }) {
            dropAutomaticLook(for: session)
        }
        logger.notice("opened remote tab \(tab.id, privacy: .public) on \(spec.server.logLabel, privacy: .public)")
        return tab
    }

    /// Opens a terminal in a new split to the right of `window`'s focused
    /// terminal Pane. `isAgreed` as in `reattachRemoteTerminal`. Call from user-event handlers.
    @discardableResult
    func openRemoteTerminalInSplit(on server: RemoteServerRef, _ request: RemoteTerminalRequest, isAgreed: Bool = false, in window: WindowRuntime?) -> TabRuntime? {
        guard remoteTerminalsEnabled, let (_, pane) = remoteTargetPane(paneID: nil, in: window), pane.kind == .terminal else { return nil }
        let (spec, member) = reopenSpec(server, request, isAgreed: isAgreed, besidePaneID: pane.id)
        let tab = splitRemoteTerminal(spec, from: pane.id, direction: .horizontal)
        if let tab, let member { mark(tab, as: member) }
        return tab
    }

    /// The spec for a terminal opened next to what the Pane shows, and what it
    /// is of the running Project in that Pane's Session, if anything.
    private func reopenSpec(_ server: RemoteServerRef, _ request: RemoteTerminalRequest, isAgreed: Bool, besidePaneID paneID: UUID) -> (RemoteTabSpec, RunMember?) {
        let own = locate(paneID: paneID).map { [$0.1] } ?? []
        let terminalID = request.reopenedTerminalID
        let labels = terminalID.flatMap { remoteTerminalRegistry.placementLabels(pin: server.pin, terminalID: $0) } ?? [:]
        func member(among sessions: [SessionRuntime]) -> RunMember? {
            terminalID.flatMap { runMember($0, pin: server.pin, labels: labels, among: sessions) }
        }
        let isRunMember = member(among: windows.flatMap(\.sessions)) != nil || isLabelledRunMember(labels)
        return (reopenSpec(server, request, isAgreed: isAgreed, isRunMember: isRunMember), member(among: own))
    }

    /// Watches a terminal that a program in one of ours started, in a new Tab
    /// at the end of `window`'s focused terminal Pane, which the user agreed to.
    /// Selects and focuses nothing, and isn't a Tab that local agents may read.
    /// A terminal that has a Tab here keeps that one. Call from user-event handlers.
    @discardableResult
    func openRemoteTerminalInBackground(on server: RemoteServerRef, terminalID: String, in window: WindowRuntime?) -> TabRuntime? {
        if let open = remoteTabs().first(where: { $0.remote?.terminalID == terminalID && $0.remote?.server.pin == server.pin }) { return open }
        guard remoteTerminalsEnabled, let (_, pane) = remoteTargetPane(paneID: nil, in: window), pane.kind == .terminal else { return nil }
        let (reopened, member) = reopenSpec(server, .attach(terminalID: terminalID, role: .observer), isAgreed: true, besidePaneID: pane.id)
        let spec = stampingRemoteControl(reopened)
        guard let tab = pane.addRemoteTab(spec, select: false) else { return nil }
        wireCreateRefusal(tab)
        wireRegistry(tab, spec: spec)
        wireDemotion(tab)
        wireProgramRequests(tab)
        if let member { mark(tab, as: member) }
        logger.notice("opened remote tab \(tab.id, privacy: .public) in the background on \(server.logLabel, privacy: .public)")
        return tab
    }

    /// Creates a remote terminal at once, with no sheet: on `server` (nil:
    /// the folder rule's server) in `paneID` (nil: the focused terminal Pane
    /// of `window`, else of the key Window), in the folder the rule picks
    /// from `source` (nil: the Pane's active Tab). Before the paired servers
    /// have loaded, only on the Session's own server: the Tab keeps
    /// connecting, rather than a local one opening instead. Call from
    /// user-event handlers: focus moves to the new Tab.
    @discardableResult
    func createRemoteTerminal(
        on server: RemoteServerRef? = nil,
        paneID: UUID? = nil,
        source: TabRuntime? = nil,
        placement: RemoteCreatePlacement = .tab,
        in window: WindowRuntime? = nil
    ) -> RemoteCreateOutcome {
        let state = remoteMenuState()
        let target = remoteTargetPane(paneID: paneID, in: window)
        let session = target.flatMap { locate(paneID: $0.1.id)?.1 }
        let unlistedHome: RemoteServerRef? = if let server, remoteTerminalsEnabled, !remoteServerDirectory.hasLoaded,
                                               server == session?.remoteHome?.server { server } else { nil }
        guard state.isVisible || unlistedHome != nil else {
            // The last server isn't paired any more: no Tab on this Mac instead.
            return remoteTerminalsEnabled && session?.runPlace != nil ? .unavailable : .gateClosed
        }
        guard let (_, pane) = target, pane.kind == .terminal else { return .unavailable }
        let creatable = unlistedHome.map { [$0] } ?? RemoteTerminalsMenu.createServers(state.servers, denied: state.denied)
        let src = RemoteCreateRule.source(for: source ?? pane.activeTab)
        let home = session?.remoteHome.map { RemoteCreateRule.ProjectHome(pin: $0.server.pin, folder: $0.folder) }
        guard let pick = RemoteCreateRule.server(
            creatable: creatable, explicit: server, source: src,
            projectPin: home?.pin,
            defaultPin: RemoteCreateMemory.defaultServerPin(preferences),
            lastUsedPin: RemoteCreateMemory.lastServerPin(preferences)
        ) else { return .unavailable }
        if remoteSignInNeeded(pin: pick.pin) != nil {
            signInThen(server: pick) { store in
                _ = store.createRemoteTerminal(on: pick, paneID: pane.id, source: source, placement: placement, in: window)
            }
            return .signingIn
        }
        let folder = RemoteCreateRule.folder(
            serverPin: pick.pin, source: src, project: home,
            lastFolder: RemoteCreateMemory.lastFolder(forPin: pick.pin, defaults: preferences)
        )
        // A Tab made in a Project's Session carries the Project but no slot,
        // unless the Project runs on that server: then it gets a place there.
        var labels: [String: String] = [:]
        var tags: [String] = []
        let run = Self.runToJoin(session, pin: pick.pin)
        let runSlot = run.map { _ in UUID().uuidString.lowercased() }
        if let projectID = session?.projectID, home?.pin == pick.pin || run != nil {
            labels[ProjectSlotRequest.projectLabel] = projectID.uuidString.lowercased()
            if let run, let runSlot { labels = RunJoin.labels(run, slot: runSlot) }
            // One that only runs there has the name that the server gave.
            let name = projectStore.project(id: projectID)?.name ?? (run == nil ? nil : session?.projectBase(for: projectID)?.name)
            tags = name.map { BelfryTerminalTags.project(named: $0) } ?? []
        }
        let spec = remoteTabSpecFactory(pick, .create(workingDirectory: folder, command: nil, labels: labels, tags: tags))
        let tab: TabRuntime?
        switch placement {
        case .tab:
            tab = openRemoteTerminal(spec, inPaneID: pane.id)
        case .split(let direction):
            tab = splitRemoteTerminal(spec, from: pane.id, direction: direction)
        }
        guard let tab else { return .unavailable }
        tab.runSlot = runSlot
        tab.isAddedToRun = run != nil
        if let run { tab.remote?.joinsUnsavedProject = projectStore.project(id: run.projectID) == nil }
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
            case .signingIn:
                return nil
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
            case .created, .signingIn:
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
        switch spec.request {
        case .attach(let id, _), .restore(let id, _), .runMember(let id):
            spec.knownDescription = spec.knownDescription ?? remoteTerminalRegistry.knownDescription(pin: spec.server.pin, terminalID: id)
            spec.knownFolder = spec.knownFolder ?? remoteTerminalRegistry.knownFolder(pin: spec.server.pin, terminalID: id)
        case .create, .projectSlot, .runSlot:
            break
        }
        return spec
    }

    func splitRemoteTerminal(_ spec: RemoteTabSpec, from paneID: UUID, direction: SplitDirection) -> TabRuntime? {
        guard let (window, session) = locate(paneID: paneID) else { return nil }
        let tab = TabRuntime(remote: stampingRemoteControl(spec))
        let isSessionSelected = window.selectedSessionID == session.id && window.isWindowVisible
        guard let newPane = session.tree.splitPane(id: paneID, direction: direction, tabs: [tab], isSessionSelected: isSessionSelected) else { return nil }
        wireRemoteTab(tab, spec: spec)
        window.focusPane(id: newPane.id)
        return tab
    }

    /// Opens Tabs that may show other terminals (`RemoteTabSpec.isAgreed`) for a program, in the order given:
    /// next to `tabID`, or in `paneCount` new Panes beside its Pane (`ProgramShowPlan.columns`),
    /// wherever that Tab is now. Selects and focuses nothing, and they aren't Tabs that local agents
    /// may read. One place for each, or nil and nothing opened when the gate is off or `tabID` is gone.
    /// Event-origin only.
    func showRemoteTerminals(
        _ specs: [RemoteTabSpec], beside tabID: UUID, placement: ChannelTerminalShow.Placement, paneCount: Int
    ) -> [WindowRuntime.BellLocation]? {
        guard remoteTerminalsEnabled, !specs.isEmpty, let window = windows.first(where: { $0.locate(tabID: tabID) != nil }),
              let asking = window.locate(tabID: tabID), asking.pane.kind == .terminal || placement != .tab else { return nil }
        let specs = specs.map { spec in
            var spec = stampingRemoteControl(spec)
            spec.isAgreed = true
            return spec
        }
        let tree = asking.session.tree
        var tabs: [TabRuntime] = []
        switch placement {
        case .tab:
            let first = asking.pane.tabs.firstIndex { $0.id == tabID }.map { $0 + 1 } ?? asking.pane.tabs.count
            tabs = specs.enumerated().compactMap { asking.pane.addRemoteTab($1, select: false, at: first + $0) }
        case .right:
            tabs = specs.map { TabRuntime(remote: $0) }
            guard tree.addColumn(rightOf: asking.pane.id, panes: ProgramShowPlan.columns(tabs, paneCount: paneCount)) else { return nil }
        case .down:
            tabs = specs.map { TabRuntime(remote: $0) }
            let isSessionSelected = window.selectedSessionID == asking.session.id && window.isWindowVisible
            guard tree.splitPane(id: asking.pane.id, direction: .vertical, tabs: tabs, movesFocus: false, isSessionSelected: isSessionSelected) != nil
            else { return nil }
        }
        for (tab, spec) in zip(tabs, specs) {
            wireRemoteTab(tab, spec: spec)
        }
        return tabs.compactMap { window.locate(tabID: $0.id) }
    }

    func wireRemoteTab(_ tab: TabRuntime, spec: RemoteTabSpec) {
        wireCreateRefusal(tab)
        wireRegistry(tab, spec: spec)
        wireDemotion(tab)
        wireProgramRequests(tab)
    }

    /// A refusal for lack of create permission drops the server from every
    /// create entry until it answers that this Mac may. Set before the bridge's first
    /// main-queue hop can deliver a state.
    func wireCreateRefusal(_ tab: TabRuntime) {
        tab.remote?.onCreateRefused = { [weak self] server in
            self?.remoteServerDirectory.noteCreateRefused(pin: server.pin)
        }
    }

    /// Tells the Remote Terminals registry once the Tab's terminal id is
    /// known: a create is remembered as this Mac's own, and any Tab counts
    /// as having seen how its terminal ended.
    func wireRegistry(_ tab: TabRuntime, spec: RemoteTabSpec) {
        guard let remote = tab.remote else { return }
        let pin = spec.server.pin
        let isCreate = if case .create = spec.request { true } else { false }
        _ = remote.whenTerminalIDKnown { [weak self] terminalID in
            guard let self, let terminalID else { return }
            if isCreate {
                self.remoteTerminalRegistry.noteCreated(pin: pin, terminalID: terminalID)
            } else {
                self.remoteTerminalRegistry.noteShown(pin: pin, terminalID: terminalID)
                self.remoteTerminalRegistry.startPollIfNeeded()
            }
        }
    }

    /// Terminals that a server started, or may have started, for a Tab that
    /// doesn't show them: the registry lists them (`RemoteControlRegistry`).
    func wireLostCreates() {
        remoteControl.reportLostCreates { [weak self] pin, terminalID in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.remoteTerminalRegistry.noteCreated(pin: pin, terminalID: terminalID) }
            }
        } onUnansweredCreate: { [weak self] pin in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.remoteTerminalRegistry.noteCreateUnanswered(pin: pin) }
            }
        }
    }

    /// A Tab that gave up on its server has the registry ask that server, even
    /// if nothing else would.
    func wireWaitingTabs() {
        remoteControl.reportWaitingTabs { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.remoteTerminalRegistry.startPollIfNeeded() }
            }
        }
    }

    /// The servers whose Tabs, shown or not, gave up and wait for them.
    private func remoteWaitingPins() -> Set<String> {
        let shown = remoteTabs().compactMap(\.remoteBridge).filter { $0.currentConnection == .unreachable }.map(\.server.pin)
        return remoteControl.listens.waitingPins.union(shown)
    }

    /// A server answered the registry: its Tabs that gave up on it, in every
    /// Window, try once more.
    private func remoteServerAnswered(pin: String) {
        if featureFlags.projectRuns { arrangementSender.serverAnswered(pin: pin) }
        remoteControl.listens.serverAnswered(pin: pin)
        remoteReturns.serverAnswered(pin: pin, tabs: remoteTabs().compactMap(\.remoteBridge).filter { $0.server.pin == pin })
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

    /// Sends what programs in the Tab's terminal ask to `programRequestChanged`. Set before the
    /// bridge's first main-queue hop, since a request nobody hears is never answered.
    func wireProgramRequests(_ tab: TabRuntime) {
        tab.remote?.onProgramRequest = { [weak self, weak tab] event in
            guard let self, let tab else { return }
            programRequestChanged(event, on: tab)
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
        if window.remoteSheet == nil { sheetOpens(on: window.id) }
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
    /// Tab. A terminal the server no longer has closes the Tab at once. With
    /// `only`, nothing is sent when the Tab has another terminal by now.
    @discardableResult
    public func endRemoteTerminal(tabID: UUID, only terminalID: String? = nil) async -> Result<Void, GatewayCallError> {
        guard let bridge = remoteTabs().first(where: { $0.id == tabID })?.remoteBridge else {
            return .failure(.other("Not a remote Tab."))
        }
        return await finishRemoteEnd(bridge.endOnServer(only: terminalID), tabID: tabID, pin: bridge.server.pin)
    }

    func finishRemoteEnd(_ end: Task<Result<Void, GatewayCallError>, Never>, tabID: UUID, pin: String) async -> Result<Void, GatewayCallError> {
        defer { remoteTerminalRegistry.noteChanged(pin: pin) }
        let result = await end.value
        if case .failure(.belfry(.http(404, _))) = result {
            closeTabUnrecorded(id: tabID)
            return .success(())
        }
        return result
    }

    /// End Remote Terminal on a listed terminal with no Tab here, by the
    /// same rule as a Tab's: looks the terminal and the program in front up
    /// now, ends it at once when no other client is attached, no agent runs it
    /// and its shell is at the prompt, and otherwise has the End sheet ask
    /// first; a failed lookup asks too. Nil when End
    /// doesn't apply. A press while this terminal's lookup or terminate runs
    /// joins it; one while its sheet shows does nothing. The task's result
    /// is nil when the sheet asks or the request was dropped.
    @discardableResult
    func requestEndRemoteTerminal(terminal: TerminalInfo, on server: RemoteServerRef, access: RemoteServerAccess?,
                                  in window: WindowRuntime) -> Task<Result<Void, GatewayCallError>?, Never>? {
        guard remoteMenuState().isVisible, terminal.state == .running, access?.offers(.end, on: terminal) == true else { return nil }
        let target = PendingRemoteEnd.Target.terminal(pin: server.pin, terminalID: terminal.id)
        if let running = remoteListEndsInFlight[Self.listedEndKey(server.pin, terminal.id)] {
            return Task { await running.task.value }
        }
        if window.pendingRemoteEnd?.target == target { return Task { nil } }
        let terminalID = terminal.id
        logger.notice("end listed remote terminal requested: \(terminalID, privacy: .public) on \(server.logLabel, privacy: .public)")
        let task = runListedRemoteEnd(pin: server.pin, terminalID: terminalID) { [weak window] store in
            let lookup = await store.lookUpListedEnd(server: server, terminalID: terminalID, fallbackAccess: access)
            guard let window, store.listedEndStillApplies(pin: server.pin) else {
                logger.notice("end listed remote terminal dropped: the gate closed or the server was unpaired during the lookup")
                return nil
            }
            let others: Int?
            var activity = ForegroundActivity.unknown
            var agent: String?
            switch lookup {
            case .current(let info):
                activity = await store.lookAtFront(of: terminalID, on: server)
                guard store.listedEndStillApplies(pin: server.pin), !store.isQuitting() else {
                    logger.notice("end listed remote terminal dropped: the gate closed, the server was unpaired or Batty quits")
                    return nil
                }
                let users = Self.users(of: info, access: access)
                if users.others == 0, users.agent == nil, activity == .idle {
                    return await store.terminateListed(server: server, terminalID: terminalID)
                }
                (others, agent) = users
            case .failed:
                others = nil
            case .notApplicable:
                logger.notice("end listed remote terminal dropped: \(terminalID, privacy: .public) ended or can't be ended")
                return nil
            }
            guard window.pendingCloseRequest == nil else {
                logger.notice("end listed remote terminal dropped: the window asks about a close")
                return nil
            }
            window.pendingRemoteEnd = PendingRemoteEnd(
                target: target,
                // A named agent by the name its row has, not by its description.
                terminalTitle: RemoteNamedAgent.name(of: terminal, myKeyHash: access?.deviceKeyHash) ?? RemoteTerminalRegistry.name(of: terminal),
                server: server.name, others: others, activity: activity,
                access: access, agent: agent)
            return nil
        }
        return Task { await task.value }
    }

    /// Who uses a listed terminal: its clients, and its agent when it is one's.
    private static func users(of info: TerminalInfo, access: RemoteServerAccess?) -> (others: Int?, agent: String?) {
        let agent: String? = RemoteTerminalGroups.isAgent(info)
            ? RemoteNamedAgent.name(of: info, myKeyHash: access?.deviceKeyHash) ?? RemoteAgentLabels.of(info)?.agent
                ?? String(localized: "An agent", comment: "Before “is working in it.” when the agent has no name")
            : nil
        return (info.observerCount + (info.controller != nil ? 1 : 0), agent)
    }

    /// The program in front of a terminal, asked now. `.unknown` when no answer
    /// comes within the time limit. `wait`: seconds until something that was
    /// typed just now has started.
    func lookAtFront(of terminalID: String, on server: RemoteServerRef, wait: TimeInterval = 0) async -> ForegroundActivity {
        let front = FirstAnswer<ForegroundActivity>()
        let (clock, data) = (remoteCloseClock, remoteViewData)
        let limit = Task {
            await clock.sleep(for: Self.remoteCloseCheckLimit)
            if !Task.isCancelled { front.give(.unknown) }
        }
        var look: RemoteForegroundLook?
        let looking = Task {
            if wait > 0 { await clock.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            let started = RemoteForegroundLook(data: data, server: server, terminalID: terminalID)
            look = started
            front.give(await started.result())
        }
        let activity = await front.get()
        limit.cancel()
        looking.cancel()
        look?.cancel()
        return activity
    }

    nonisolated static func listedEndKey(_ pin: String, _ terminalID: String) -> String { "\(pin)/\(terminalID)" }

    enum ListedEndLookup {
        /// Listed, running, and this Mac may end it.
        case current(TerminalInfo)
        /// Gone, ended, or no longer this Mac's to end.
        case notApplicable
        /// The server couldn't be asked.
        case failed(GatewayCallError)
    }

    /// One listing and one access check made now. Access falls back to
    /// `fallbackAccess`, then the registry's, when the device call fails.
    func lookUpListedEnd(server: RemoteServerRef, terminalID: String, fallbackAccess: RemoteServerAccess?) async -> ListedEndLookup {
        let calls = remoteCalls
        async let listing = RemoteTerminalQuery.terminals(calls, server.target)
        async let device = try? RemoteTerminalQuery.device(calls, server.target).get()
        let (terminals, deviceInfo) = await (listing, device)
        let list: [TerminalInfo]
        switch terminals {
        case .success(let listed): list = listed
        case .failure(let error): return .failed(error)
        }
        guard let info = list.first(where: { $0.id == terminalID }), info.state == .running else { return .notApplicable }
        let access = deviceInfo.map { RemoteServerAccess(server: nil, device: $0, clientName: belfryClientName) }
            ?? fallbackAccess ?? remoteTerminalRegistry.snapshots[server.pin]?.access
        return access?.offers(.end, on: info) == true ? .current(info) : .notApplicable
    }

    /// The gate is open and `pin` is still a paired server.
    func listedEndStillApplies(pin: String) -> Bool {
        remoteMenuState().isVisible && remoteServerDirectory.servers.contains { $0.pin == pin }
    }

    /// Runs one End step for a listed terminal, kept in
    /// `remoteListEndsInFlight` until it finishes.
    @discardableResult
    private func runListedRemoteEnd(pin: String, terminalID: String,
                                    _ work: @escaping @MainActor (AppStateStore) async -> Result<Void, GatewayCallError>?)
        -> Task<Result<Void, GatewayCallError>?, Never> {
        let key = Self.listedEndKey(pin, terminalID)
        let token = UUID()
        let task = Task { [weak self] () -> Result<Void, GatewayCallError>? in
            guard let self else { return nil }
            let result = await work(self)
            if self.remoteListEndsInFlight[key]?.token == token { self.remoteListEndsInFlight[key] = nil }
            return result
        }
        remoteListEndsInFlight[key] = (token, task)
        return task
    }

    private func terminateListed(server: RemoteServerRef, terminalID: String) async -> Result<Void, GatewayCallError> {
        let result: Result<Void, GatewayCallError>
        noteEndAsked(true, pin: server.pin, terminalID: terminalID)
        do throws(GatewayCallError) {
            _ = try await remoteCalls.call(.terminate(server.target, id: terminalID))
            result = .success(())
            remoteTerminalRegistry.clearEndError(pin: server.pin)
        } catch {
            noteEndAsked(false, pin: server.pin, terminalID: terminalID)
            logger.error("end listed remote terminal failed: \(String(describing: error), privacy: .public)")
            result = .failure(error)
        }
        remoteTerminalRegistry.noteChanged(pin: server.pin)
        return result
    }

    /// The End sheet's confirm for a listed terminal: looks it up again and
    /// ends it only while it is still listed, running and this Mac's to end,
    /// its server is still paired, and the gate is open. Asks again when the
    /// sheet named nobody else and somebody uses it by now.
    private func confirmListedRemoteEnd(_ request: PendingRemoteEnd, pin: String, terminalID: String, in window: WindowRuntime?) {
        let access = request.access
        guard remoteListEndsInFlight[Self.listedEndKey(pin, terminalID)] == nil,
              listedEndStillApplies(pin: pin),
              let server = remoteServerDirectory.servers.first(where: { $0.pin == pin }) else {
            logger.notice("end listed remote terminal confirm dropped: \(terminalID, privacy: .public) changed while the sheet showed")
            return
        }
        runListedRemoteEnd(pin: pin, terminalID: terminalID) { [weak window] store in
            let lookup = await store.lookUpListedEnd(server: server, terminalID: terminalID, fallbackAccess: access)
            guard store.listedEndStillApplies(pin: pin), !store.isQuitting() else {
                logger.notice("end listed remote terminal confirm dropped: the gate closed, the server was unpaired or Batty quits")
                return nil
            }
            switch lookup {
            case .current(let info):
                let users = Self.users(of: info, access: access)
                if request.others == 0, users.others != 0 {
                    store.askAgainAboutRemoteEnd(request, others: users.others, agent: users.agent, in: window)
                    return nil
                }
            case .notApplicable:
                logger.notice("end listed remote terminal confirm dropped: \(terminalID, privacy: .public) ended or can't be ended")
                return nil
            case .failed(let error):
                logger.error("end listed remote terminal confirm couldn't reach the server: \(String(describing: error), privacy: .public)")
                store.reportConfirmedListedEndFailure(error, server: server)
                return .failure(error)
            }
            let result = await store.terminateListed(server: server, terminalID: terminalID)
            if case .failure(let error) = result { store.reportConfirmedListedEndFailure(error, server: server) }
            return result
        }
    }

    /// The user confirmed End and the sheet is gone, so a failure shows
    /// beside the server in the Remote Terminals popover.
    private func reportConfirmedListedEndFailure(_ error: GatewayCallError, server: RemoteServerRef) {
        let message = RemoteTerminalError(error, operation: .terminate, serverName: server.name).message
        remoteTerminalRegistry.noteEndFailed(pin: server.pin, message: message)
    }

    /// Clears each Window's End sheet for a listed terminal that is no
    /// longer running, whose server is unpaired, or when the gate closed.
    /// Called from refresh completions and server-list events.
    func dropStaleListedEnds() {
        dropStaleProjectEnds()
        dropStaleRestarts()
        dropStaleStartsAgain()
        for window in windows {
            guard case .terminal(let pin, let terminalID)? = window.pendingRemoteEnd?.target else { continue }
            let stillRunning: Bool = {
                guard listedEndStillApplies(pin: pin) else { return false }
                guard let snapshot = remoteTerminalRegistry.snapshots[pin], snapshot.status == .connected else { return true }
                return snapshot.shown.contains { $0.id == terminalID && $0.state == .running }
            }()
            if !stillRunning {
                logger.notice("end listed remote terminal sheet cleared: \(terminalID, privacy: .public) is gone")
                window.pendingRemoteEnd = nil
            }
        }
    }

    /// Closes a remote Tab whose terminal is gone, so Reconnect Last Remote
    /// Terminal doesn't offer it.
    func closeTabUnrecorded(id tabID: UUID) {
        remoteTabsClosingUnrecorded.insert(tabID)
        defer { remoteTabsClosingUnrecorded.remove(tabID) }
        closeTab(id: tabID)
    }

    /// End Remote Terminal, asking first when other clients are attached,
    /// when a program runs in it, when either can't be looked up in time, or
    /// when the agent that created the terminal is in control. Nil when End doesn't apply (the
    /// caller beeps); otherwise the lookup, for tests to await. A press
    /// while this Tab's lookup or terminate runs, or its sheet shows, does
    /// nothing. A Tab closed or replaced during the lookup is dropped.
    /// `window` nil is the Window holding the Tab. Call from user-event
    /// handlers.
    @discardableResult
    func requestEndRemoteTerminal(tabID: UUID, in window: WindowRuntime? = nil) -> Task<Void, Never>? {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), remoteTabOffers(for: tab).end,
              let bridge = tab.remoteBridge, let remote = tab.remote,
              let window = window ?? windows.first(where: { $0.locate(tabID: tabID) != nil }) else { return nil }
        if let running = remoteEndsInFlight[tabID] { return running.task }
        if let close = remoteClosesInFlight[tabID] {
            let group = windows.flatMap(\.closesSeveral).first { $0.runs.contains { $0 === close } }
            // Its end is out already, or Tabs close with it at this moment.
            if close.isEnding || group?.isCarryingOut == true { return close.task ?? Task {} }
            // This choice takes the place of a close that has done nothing yet.
            group?.drop()
            close.drop()
            remoteClosesInFlight[tabID] = nil
            remote.isClosing = false
        }
        if window.pendingRemoteEnd?.tabID == tabID { return Task {} }
        let title = TabTitleFormatter.chipTitle(for: tab)
        let server = remote.server.name
        let agent = remote.agent?.agent
        let terminalID = remote.terminalID
        logger.notice("end remote terminal requested: tab \(tabID, privacy: .public)")
        return runRemoteEnd(tabID: tabID) { [weak window] store in
            guard await store.ensureRecentSignIn(server: remote.server) else { return }
            let (others, activity) = await store.lookUpEnd(of: remote, bridge: bridge)
            guard let window, !store.isQuitting(), window.locate(tabID: tabID) != nil,
                  let current = store.remoteTabs().first(where: { $0.id == tabID }), current.remoteBridge === bridge,
                  current.remote?.terminalID == terminalID, store.remoteTabOffers(for: current).end else {
                logger.notice("end remote terminal dropped: tab \(tabID, privacy: .public) closed during the lookup")
                return
            }
            let agentInControl = store.remoteAgentInControl(of: current)
            if others == 0, !agentInControl, activity == .idle {
                await store.endRemoteTerminal(tabID: tabID, only: terminalID)
                return
            }
            guard window.pendingCloseRequest == nil else {
                logger.notice("end remote terminal dropped: the window asks about a close")
                return
            }
            window.pendingRemoteEnd = PendingRemoteEnd(
                tabID: tabID, terminalTitle: title, server: server, others: others, activity: activity, bridge: bridge,
                terminalID: terminalID, agent: agentInControl ? agent : nil)
        }
    }

    /// Who else is attached and what runs in front, both asked now.
    /// What isn't answered within the time limit can't be told.
    private func lookUpEnd(of remote: RemoteTabModel, bridge: RemoteTerminalBridge) async -> (others: Int?, activity: ForegroundActivity) {
        guard let terminalID = remote.terminalID else { return (await attachedClients(of: remote, bridge: bridge), .unknown) }
        let (typed, inputAt) = (bridge.typedSequence, remote.lastInputAt)
        let (connection, known) = (bridge.currentConnection, remote.connection)
        let settles = Self.remoteCloseTypingSettles
        let front = Task {
            await self.lookAtFront(of: terminalID, on: remote.server, wait: settles - max(0, remote.secondsSinceInput ?? settles))
        }
        let found = await attachedClients(of: remote, bridge: bridge)
        let activity = await front.value
        // What was typed since can run by now.
        let hasTyped = bridge.typedSequence != typed || remote.lastInputAt != inputAt
        // Another Mac can have taken control since the server counted.
        let hasMoved = bridge.currentConnection != connection || remote.connection != known
        return (hasMoved ? nil : found, hasTyped ? .unknown : activity)
    }

    /// The other clients of a Tab's terminal, asked now. Nil when no answer
    /// comes within the time limit, or when control moved meanwhile.
    private func attachedClients(of remote: RemoteTabModel, bridge: RemoteTerminalBridge) async -> Int? {
        let (connection, known) = (bridge.currentConnection, remote.connection)
        let others = FirstAnswer<Int?>()
        Task { others.give(await bridge.attachedClients()) }
        let clock = remoteCloseClock
        let limit = Task {
            await clock.sleep(for: Self.remoteCloseCheckLimit)
            if !Task.isCancelled { others.give(nil) }
        }
        let found = await others.get()
        limit.cancel()
        return bridge.currentConnection == connection && remote.connection == known ? found : nil
    }

    /// The End sheet named nobody else, and by the answer somebody uses the
    /// terminal, or may. It ends only once the user has read that.
    private func askAgainAboutRemoteEnd(_ request: PendingRemoteEnd, others: Int?, agent: String?, in window: WindowRuntime?) {
        // The sheet that was just answered can still be closing, so an attached one doesn't count.
        guard let window, window.pendingCloseRequest == nil, window.pendingRemoteEnd == nil else {
            return logger.notice("end remote terminal dropped: somebody else uses it now, and the window can't ask")
        }
        logger.notice("end remote terminal asks again: somebody else may use it now")
        window.pendingRemoteEnd = request.asking(others: others, agent: agent)
    }

    /// The End sheet's confirm. Ends nothing when the Tab is no longer a
    /// remote Tab on the bridge the sheet asked about, or End no longer
    /// applies (its terminal ended while the sheet showed). Asks again when the
    /// sheet named nobody else and somebody uses the terminal by now.
    func confirmRemoteEnd(_ request: PendingRemoteEnd, in window: WindowRuntime?) {
        let tabID: UUID
        switch request.target {
        case .tab(let id):
            tabID = id
        case .terminal(let pin, let terminalID):
            confirmListedRemoteEnd(request, pin: pin, terminalID: terminalID, in: window)
            return
        }
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), let bridge = tab.remoteBridge,
              bridge === request.bridge, tab.remote?.terminalID == request.terminalID, remoteTabOffers(for: tab).end else {
            logger.notice("end remote terminal confirm dropped: tab \(tabID, privacy: .public) changed while the sheet showed")
            return
        }
        let server = tab.remote?.server
        runRemoteEnd(tabID: tabID) { store in
            if let server { guard await store.ensureRecentSignIn(server: server) else { return } }
            if request.others == 0, let remote = tab.remote {
                let others = await store.attachedClients(of: remote, bridge: bridge)
                guard !store.isQuitting(), store.remoteTabs().contains(where: { $0 === tab }), tab.remoteBridge === bridge else { return }
                if others != 0 {
                    let agent = store.remoteAgentInControl(of: tab) ? remote.agent?.agent : request.agent
                    return store.askAgainAboutRemoteEnd(request, others: others, agent: agent, in: store.window(holdingTab: tabID))
                }
            }
            guard !store.isQuitting() else { return logger.notice("end remote terminal dropped: Batty quits") }
            await store.endRemoteTerminal(tabID: tabID, only: request.terminalID)
        }
    }

    /// Runs one End step for `tabID`, kept in `remoteEndsInFlight` until it
    /// finishes.
    @discardableResult
    func runRemoteEnd(tabID: UUID, _ work: @escaping @MainActor (AppStateStore) async -> Void) -> Task<Void, Never> {
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await work(self)
            if self.remoteEndsInFlight[tabID]?.token == token { self.remoteEndsInFlight[tabID] = nil }
        }
        remoteEndsInFlight[tabID] = (token, task)
        return task
    }

    /// End Remote Terminal on the focused remote Tab.
    @discardableResult
    func requestEndRemoteTerminal(in window: WindowRuntime) -> Task<Void, Never>? {
        guard let tab = focusedRemoteTab(in: window) else { return nil }
        return requestEndRemoteTerminal(tabID: tab.id, in: window)
    }

    /// Disconnect on the remote Tab `tabID`, in whichever Window it is. False
    /// when it isn't one.
    @discardableResult
    func disconnectTab(id tabID: UUID) -> Bool {
        windows.first { $0.locate(tabID: tabID) != nil }?.disconnectTab(id: tabID) ?? false
    }

    /// Disconnect on the focused remote Tab. False when a local Tab or a view
    /// is focused, and the caller beeps.
    @discardableResult
    func disconnectRemoteTab(in window: WindowRuntime) -> Bool {
        guard let tab = focusedRemoteTab(in: window) else { return false }
        return window.disconnectTab(id: tab.id)
    }

    /// Records the last closing remote Tab whose terminal still runs, for
    /// Reconnect Last Remote Terminal. Called from every close path while
    /// the Tabs are still in the tree.
    func noteClosingRemoteTabs(_ ids: Set<UUID>, withSession: Bool = false) {
        guard !HostTerminalLifecycle.isTerminating else { return }
        noteClosingRunTabs(ids, withSession: withSession)
        var record: ClosedRemoteTab?
        for tab in remoteTabs() where ids.contains(tab.id) && !remoteTabsClosingUnrecorded.contains(tab.id)
            && remoteClosesInFlight[tab.id]?.isEnding != true {
            guard let remote = tab.remote, let terminalID = remote.terminalID else { continue }
            let connection = tab.remoteBridge?.currentConnection ?? remote.connection
            switch connection {
            case .ended, .stopped(.gone), .stopped(.notOwn): continue
            default: break
            }
            // A known non-own terminal isn't reconnected; an unknown owner is
            // recorded, and the restore probe decides when it reopens. One of a
            // running Project counts when this Mac may control it.
            if remote.control?.creatorIsMine == false, remote.control?.runMemberMayTake != true { continue }
            // Nobody controls a released terminal, so Reconnect Last asks for
            // control; a displaced Tab was the controller, and a person's
            // Reconnect Last takes control back as Reconnect does.
            let role: TerminalRole = connection == .live(.controller) || connection == .stopped(.released)
                || connection == .stopped(.displaced) ? .controller : .observer
            record = ClosedRemoteTab(server: remote.server, terminalID: terminalID, role: role, isRunMember: tab.runSlot != nil || tab.remoteBridge?.isRunMember == true)
        }
        if let record, record != lastClosedRemoteTab { lastClosedRemoteTab = record }
        for window in windows {
            for session in window.sessions {
                for pane in session.tree.allPanes {
                    for tab in pane.tabs where ids.contains(tab.id) && !remoteTabsClosingUnrecorded.contains(tab.id) {
                        guard let remote = tab.remote, let terminalID = remote.terminalID else { continue }
                        remoteTerminalRegistry.noteLastPane(pin: remote.server.pin, terminalID: terminalID, paneID: pane.id)
                    }
                }
            }
        }
        var pins: [String] = []
        for tab in remoteTabs() where ids.contains(tab.id) {
            if let pin = tab.remote?.server.pin, !pins.contains(pin) { pins.append(pin) }
        }
        for pin in pins { remoteTerminalRegistry.noteChanged(pin: pin) }
    }

    /// What Start My Own needs for a remote Tab: the Tab, its Session, the
    /// Session's Project and the slot's create request, built from the
    /// Project's layout so it works on a restored Tab too. Nil unless the
    /// Tab observes a slot of its own Session's Project that another device
    /// started. Read-only: the menu calls it to decide whether to show the
    /// item.
    func startMyOwnTarget(tabID: UUID) -> (tab: TabRuntime, session: SessionRuntime, project: Project, request: ProjectSlotRequest)? {
        for session in windows.flatMap(\.sessions) {
            for pane in session.tree.allPanes {
                guard let tab = pane.tabs.first(where: { $0.id == tabID }) else { continue }
                guard let observed = tab.remote?.observedSlot,
                      let projectID = session.projectID,
                      projectID.uuidString.lowercased() == observed.projectID.lowercased(),
                      let saved = projectStore.project(id: projectID),
                      case let project = effectiveProject(saved, for: session),
                      project.opensRemotely, let remote = project.remote,
                      let (paneIndex, tabIndex) = ProjectSlotRequest.parseSlot(observed.slot),
                      project.layout.panes.indices.contains(paneIndex),
                      project.layout.panes[paneIndex].kind == .terminal,
                      project.layout.panes[paneIndex].tabs.indices.contains(tabIndex) else { return nil }
                let folder = remote.directory(project.layout.panes[paneIndex].tabs[tabIndex].workingDirectory)
                let request = ProjectSlotRequest(projectID: projectID, paneIndex: paneIndex, tabIndex: tabIndex, workingDirectory: folder, projectName: project.name)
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
        let runs = command != nil && tab.remote.map { remote in
            ProjectStartupTrust.runsOnStartMyOwn(
                project, onServer: remote.server.pin,
                hashRunThisOpen: session.startupCommandsRanOnServer ? session.startupCommandsHashRun : nil)
        } == true
        bridge.startOwn(request) { [weak self, weak tab] terminalID in
            // After the bridge's own state hop for the create, so the model
            // already holds the new terminal and none of the old one's folder.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard terminalID != nil, runs, let command, let self, let tab, let remote = tab.remote else {
                        if terminalID == nil, runs, let command, tab?.remote?.isNewTerminalUncertain == true {
                            tab?.startupCommandDidNotRun(command, reason: .uncertainTerminal)
                        }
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
        // Without the helper no server is listed, and the Tab still needs a way out.
        if !state.isVisible, remoteTerminalsEnabled, case .helperUnavailable? = remote.trouble {
            return RemoteTabOffers(tryAgain: remote.canRetry, remedy: remote.canRetry ? .openSettings : nil)
        }
        return remote.offers(gateOpen: state.isVisible, canControlOnServer: !state.denied.contains(remote.server.pin), canRestart: canRestart(tab))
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
              let bridge = tab.remoteBridge, let server = tab.remote?.server else { return .failure(.other("Forget doesn't apply to this Tab.")) }
        guard await ensureRecentSignIn(server: server) else { return .failure(.other("cancelled")) }
        logger.notice("forget: tab \(tabID, privacy: .public)")
        await giveUpRunPlace(of: tab)
        let result = await bridge.forgetOnServer()
        if case .success = result { closeTabUnrecorded(id: tabID) }
        remoteTerminalRegistry.noteChanged(pin: bridge.server.pin)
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

    /// Open Settings… or Sign In… beside Try Again, only when the rule offers
    /// a remedy. Open Settings… opens Settings, where the server's pairing
    /// lives. Sign In… signs in to the server's account and then tries again,
    /// here and in every other Tab that offers it for the same account. Call
    /// from user-event handlers: the sign-in sheet shows.
    @discardableResult
    func performRemoteRemedy(tabID: UUID, openSettings: @MainActor () -> Void) -> Bool {
        guard let tab = remoteTabs().first(where: { $0.id == tabID }), let remote = tab.remote,
              let remedy = remoteTabOffers(for: tab).remedy else { return false }
        logger.notice("remedy \(String(describing: remedy), privacy: .public): tab \(tabID, privacy: .public)")
        switch remedy {
        case .openSettings:
            openSettings()
        case .signIn:
            // Any sign-in will do for watching a terminal. All else goes on to
            // a create or to taking control.
            let snapshot = tab.remoteBridge?.snapshot
            let onlyObserves = snapshot?.terminalID != nil && snapshot?.role == .observer
            let server = remote.server
            remoteSignInTask = Task { [weak self] in
                guard let self, let account = await accountToSignIn(to: server, known: signInAccount(of: remote)),
                      await signIn(to: server, account: account, recent: !onlyObserves) else { return false }
                for id in [tabID] + remoteTabs(waitingFor: account, on: server.pin, besides: tabID) {
                    logger.notice("signed in; trying again: tab \(id, privacy: .public)")
                    retryRemoteTab(tabID: id)
                }
                return true
            }
        }
        return true
    }

    /// The account whose sign-in the Tab stopped for, as its error or else the
    /// directory names it.
    private func signInAccount(of remote: RemoteTabModel) -> AccountRequirements? {
        if case .stopped(.unavailable(.signInRequired(let needed))) = remote.connection { return needed.account }
        if case .stopped(.createFailed(.signInRequired(let needed))) = remote.connection { return needed.account }
        return remoteServerDirectory.account(pin: remote.server.pin)
    }

    /// Every Tab that offers Sign In… for `account`, or for the server on
    /// `pin` it was just used for. Not `signedIn`, the Tab where the user
    /// chose it: that one is tried again anyway, and still offers it until its
    /// new state arrives.
    func remoteTabs(waitingFor account: AccountRequirements, on pin: String, besides signedIn: UUID) -> [UUID] {
        let key = GatewayAccountKey(account)
        return remoteTabs().filter { tab in
            guard tab.id != signedIn, let remote = tab.remote, remoteTabOffers(for: tab).remedy == .signIn else { return false }
            guard let other = signInAccount(of: remote) else { return remote.server.pin == pin }
            return GatewayAccountKey(other) == key
        }.map(\.id)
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
              let bridge = tab.remoteBridge, let server = tab.remote?.server else { return false }
        if action == .takeControl, let agent = tab.remote?.agent, agent.creatorOnly,
           let window = windows.first(where: { $0.locate(tabID: tabID) != nil }) {
            logger.notice("take over: tab \(tabID, privacy: .public) asks first")
            window.pendingTakeOver = PendingTakeOver(
                tabID: tabID, terminalTitle: TabTitleFormatter.chipTitle(for: tab), agent: agent.agent, bridge: bridge)
            return true
        }
        if action == .takeControl, remoteSignInNeeded(pin: server.pin) != nil {
            signInThen(server: server) { store in _ = store.performRemoteControl(.takeControl, tabID: tabID) }
            return true
        }
        logger.notice("\(String(describing: action), privacy: .public): tab \(tabID, privacy: .public)")
        switch action {
        case .takeControl: bridge.takeControl()
        case .observeOnly: bridge.observeOnly()
        }
        return true
    }

    /// The Take Over dialog's confirm. Does nothing when the Tab is no longer
    /// on the bridge the dialog asked about, or Take Over no longer applies.
    func confirmTakeOver(_ request: PendingTakeOver) {
        guard let tab = remoteTabs().first(where: { $0.id == request.tabID }), let bridge = tab.remoteBridge,
              let server = tab.remote?.server, bridge === request.bridge, remoteControlAction(for: tab) == .takeControl else {
            logger.notice("take over confirm dropped: tab \(request.tabID, privacy: .public) changed while the dialog showed")
            return
        }
        if remoteSignInNeeded(pin: server.pin) != nil {
            signInThen(server: server) { [weak bridge] store in
                guard let bridge, store.remoteTabs().contains(where: { $0.remoteBridge === bridge }) else { return }
                bridge.takeControl()
            }
            return
        }
        logger.notice("take over confirmed: tab \(request.tabID, privacy: .public)")
        bridge.takeControl()
    }

    /// Who may type into the terminal on this Mac: the person while any
    /// remote Tab here holds or is taking control of it, else the agent.
    /// Sound because an agent's controller attach on an agent terminal is
    /// refused, so every control claim on one is the person's.
    func remoteInputOwner(pin: String, terminalID: String) -> RemoteInputOwner {
        let claimed = remoteTabs().contains { tab in
            guard let claim = tab.remoteBridge?.controlClaim else { return false }
            return claim.pin == pin && claim.terminalID == terminalID
        }
        return claimed ? .person : .agent
    }

    /// The agent works in the Tab's terminal right now: an agent terminal no
    /// one here has taken over.
    func remoteAgentInControl(of tab: TabRuntime) -> Bool {
        guard let remote = tab.remote, remote.agent != nil, let terminalID = remote.terminalID else { return false }
        return remoteInputOwner(pin: remote.server.pin, terminalID: terminalID) == .agent
    }

    @discardableResult
    func performRemoteControl(_ action: RemoteTabControl.Action, in window: WindowRuntime) -> Bool {
        guard let tab = focusedRemoteTab(in: window) else { return false }
        return performRemoteControl(action, tabID: tab.id)
    }

    /// Gives every remote Tab on one of `servers` that server's current
    /// short name; restored Tabs start with the saved one.
    func refreshRemoteTabServerNames(_ servers: [RemoteServerRef]) {
        let names = Dictionary(servers.map { ($0.pin, $0.name) }, uniquingKeysWith: { first, _ in first })
        for tab in remoteTabs() {
            guard let model = tab.remote, let name = names[model.server.pin] else { continue }
            model.updateServerName(name)
            tab.remoteBridge?.rename(name)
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
        remoteServerDirectory.onLoadFailed = { [weak self] problem in
            self?.noteRestoredRemoteViewsWait(problem)
        }
        remoteServerDirectory.onLocalServerKeysChanged = { [weak self] in
            self?.refreshRemoteHomes()
        }
        refreshRemoteTabServerNames(remoteServerDirectory.servers)
        refreshRemoteHomes()
        // An empty list that hasn't loaded yet isn't "no server is paired".
        if remoteServerDirectory.hasLoaded {
            resolveRestoredRemoteViews(remoteServerDirectory.servers)
        } else if let problem = remoteServerDirectory.lastingLoadProblem {
            noteRestoredRemoteViewsWait(problem)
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
        updateRemoteHomes()
        askForRemoteHomeFolders()
    }

    /// Asks for the folders the homes depend on. A changed answer, however
    /// late, updates the homes through `folderPresenceChanged`.
    /// `onlyUnknown` leaves out those that have an answer.
    func askForRemoteHomeFolders(onlyUnknown: Bool = false) {
        var limits: [String: Duration] = [:]
        for (_, project) in remoteHomeProjects() { limits.merge(projectFolders(for: project), uniquingKeysWith: max) }
        if onlyUnknown { limits = limits.filter { localFolders.keptPresence(of: $0.key) == nil } }
        guard !limits.isEmpty else { return }
        let folders = localFolders
        remoteHomeFolderCheck = Task { _ = await folders.presence(of: limits) }
    }

    func folderPresenceChanged(_ path: String) {
        guard remoteHomeFolders().contains(path) else { return }
        updateRemoteHomes()
        // A Project changed since the last question can name a new folder.
        askForRemoteHomeFolders(onlyUnknown: true)
    }

    /// The folders on this Mac that the homes of the open Sessions depend on.
    func remoteHomeFolders() -> Set<String> {
        Set(remoteHomeProjects().flatMap { projectFolders(for: $0.project).keys })
    }

    private func remoteHomeProjects() -> [(session: SessionRuntime, project: Project)] {
        let linked = windows.flatMap(\.sessions).filter { $0.projectID != nil }
        return linked.compactMap { session in
            guard let id = session.projectID, let saved = projectStore.project(id: id) else { return nil }
            let project = effectiveProject(saved, for: session)
            return project.opensRemotely ? (session, project) : nil
        }
    }

    /// Decides every open Session's home by what is known of the folders. That
    /// of one on what runs doesn't depend on its Project, which can be missing.
    func updateRemoteHomes() {
        for session in windows.flatMap(\.sessions) where session.runPlace != nil {
            let home = homeOfRun(session)
            if session.remoteHome != home { session.remoteHome = home }
        }
        for (session, project) in remoteHomeProjects() where session.runPlace == nil {
            let home: SessionRemoteHome?
            if case .remote(let server, let root, let localRoot)? = try? keptProjectOpenTarget(for: project) {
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

extension AppStateStore {
    func makeRemoteTerminalRegistry(clock: any SchedulingClock = SystemClock(), wakeCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
                                    uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> RemoteTerminalRegistry {
        let registry = RemoteTerminalRegistry(
            calls: { [weak self] in self?.remoteCalls ?? GatewayClient.shared },
            clock: clock,
            defaults: preferences,
            gateOpen: { [weak self] in self?.remoteMenuState().isVisible ?? false },
            servers: { [weak self] in self?.remoteServerDirectory.servers ?? [] },
            openTabs: { [weak self] in self?.remoteCLIOpenTabs() ?? [] },
            waitingPins: { [weak self] in self?.remoteWaitingPins() ?? [] },
            noteAccess: { [weak self] pin, access in self?.remoteServerDirectory.noteAccess(pin: pin, access: access) },
            capabilities: { [weak self] pin in self?.remoteServerDirectory.capabilities[pin] },
            isAccountedFor: { [weak self] pin, terminal in self?.isOfListedProject(terminal, pin: pin) ?? false },
            uptime: uptime,
            wakeCenter: wakeCenter,
            clientName: belfryClientName,
            data: remoteViewData,
            noteInfo: { [weak self] pin, info in self?.remoteServerDirectory.noteInfo(pin: pin, info) }
        )
        registry.onRefreshed = { [weak self] pins in
            self?.dropStaleListedEnds()
            // First, so that a check joins its question.
            self?.noteListedRuns(afterRefreshOf: pins)
            self?.checkRuns(afterRefreshOf: pins)
        }
        registry.onListed = { [weak self] pin in
            self?.dropStaleListedEnds()
            self?.noteListedRuns(afterRefreshOf: [pin], repeatsUnanswered: false)
            self?.checkForNewTabs(on: pin)
        }
        registry.onPinsChecked = { [weak self] in self?.updatePromptAlerts() }
        registry.wantsInfo = { [weak self] pin in
            guard let self, featureFlags.promptAlerts else { return false }
            return promptAlerts.lacksCapability(pin: pin)
        }
        registry.onWake = { [weak self] in self?.expectRunChecks() }
        registry.onAnswered = { [weak self] pin in self?.remoteServerAnswered(pin: pin) }
        return registry
    }

    /// At launch: the registry starts each time the paired servers load, and
    /// restored Tabs begin to listen. Both stop when the list is cleared.
    /// Nothing runs with the gate closed.
    public func startRemoteTerminalRegistry() {
        guard featureFlags.remoteTerminals else { return }
        answerGatewayTokenRequests()
        let directory = remoteServerDirectory
        accountSignIn.onSignedIn = { [weak self] account in self?.gatewayViewData?.signedIn(account) }
        directory.onLoaded = { [weak self] in
            self?.tellViewsOfPairedServers()
            if let self {
                let pins = Set(remoteServerDirectory.servers.map(\.pin))
                remoteServerHomes.keep(pins: pins)
                expectRunChecks { !pins.contains($0) }
                if featureFlags.projectRuns { runningProjects.dropUnpaired() }
            }
            self?.remoteTerminalRegistry.start()
            // `start()` does nothing without a paired server.
            self?.updatePromptAlerts()
            self?.dropStaleListedEnds()
            self?.listenToRestoredRemoteTabs()
        }
        directory.onCleared = { [weak self] in
            self?.remoteTerminalRegistry.stop()
            self?.updatePromptAlerts()
            self?.expectRunChecks()
            if let self, featureFlags.projectRuns { runningProjects.clear() }
            self?.remoteControl.listens.close()
            self?.remoteReturns.close()
            self?.remoteServerHomes.keep(pins: [])
            self?.dropStaleListedEnds()
            NotificationCenter.default.post(name: .battyRemoteTerminalsGateClosed, object: nil)
        }
        if directory.hasLoaded {
            tellViewsOfPairedServers()
            remoteTerminalRegistry.start()
            listenToRestoredRemoteTabs()
        }
    }

    private func tellViewsOfPairedServers() {
        gatewayViewData?.serversLoaded(pins: Set(remoteServerDirectory.servers.map(\.pin)))
    }

    private var gatewayViewData: GatewayRemoteData? { remoteViewData as? GatewayRemoteData }

    private func listenToRestoredRemoteTabs() {
        remoteControl.listens.open(pins: Set(remoteServerDirectory.servers.map(\.pin)))
    }
}

// MARK: - Signing in to bound servers (#0835)

extension AppStateStore {
    /// The account `pin`'s server is bound to, when this Mac has no sign-in to it recent enough
    /// to create, control, end or forget a terminal; nil for a server that isn't bound (or not
    /// known to be), which never shows a sign-in.
    func remoteSignInNeeded(pin: String) -> AccountRequirements? {
        guard let account = remoteServerDirectory.account(pin: pin), !accountSignIn.hasRecentSignIn(account) else { return nil }
        return account
    }

    /// Before a create, control, end or forget the user asked for: signs in again when the
    /// server needs a recent sign-in this Mac doesn't have. True when the action may go ahead.
    /// Only for user actions, such as opening a Project in the app; the CLI and restore never call it.
    func ensureRecentSignIn(server: RemoteServerRef) async -> Bool {
        guard let account = remoteSignInNeeded(pin: server.pin) else { return true }
        logger.notice("recent sign-in needed for \(server.logLabel, privacy: .public)")
        return await accountSignIn.signIn(account: account, serverName: server.name, recent: true)
    }

    /// Signs in first, then runs `action` if the user did. Kept in `remoteSignInTask` for tests.
    @discardableResult
    func signInThen(server: RemoteServerRef, _ action: @escaping @MainActor (AppStateStore) -> Void) -> Task<Bool, Never> {
        let task = Task { [weak self] () -> Bool in
            guard let self, await ensureRecentSignIn(server: server) else { return false }
            action(self)
            return true
        }
        remoteSignInTask = task
        return task
    }

    /// Signs in to `server`'s account: the one the directory knows, else the one the server's
    /// `ServerInfo` names. False when the server
    /// isn't bound, or the user didn't sign in. Call from user-event handlers.
    @discardableResult
    func signInToRemoteServer(_ server: RemoteServerRef, recent: Bool) async -> Bool {
        guard let account = await accountToSignIn(to: server, known: nil) else { return false }
        return await signIn(to: server, account: account, recent: recent)
    }

    private func accountToSignIn(to server: RemoteServerRef, known: AccountRequirements?) async -> AccountRequirements? {
        if let account = known ?? remoteServerDirectory.account(pin: server.pin) { return account }
        if case .info(let info)? = try? await remoteCalls.call(.info(server.target)), let account = info.account { return account }
        logger.notice("sign in: \(server.logLabel, privacy: .public) isn't bound to an account")
        return nil
    }

    private func signIn(to server: RemoteServerRef, account: AccountRequirements, recent: Bool) async -> Bool {
        let signedIn = await accountSignIn.signIn(account: account, serverName: server.name, recent: recent)
        if signedIn { remoteTerminalRegistry.noteChanged(pin: server.pin) }
        return signedIn
    }

    /// The New Remote Terminal sheet's Open: signs in first when the server needs a recent
    /// sign-in, then opens. Nil while the sign-in shows.
    @discardableResult
    func openRemoteTerminalAfterSignIn(on server: RemoteServerRef, _ request: RemoteTerminalRequest, inPaneID paneID: UUID?) -> TabRuntime? {
        guard remoteSignInNeeded(pin: server.pin) != nil else { return openRemoteTerminal(on: server, request, inPaneID: paneID) }
        signInThen(server: server) { store in _ = store.openRemoteTerminal(on: server, request, inPaneID: paneID) }
        return nil
    }

    /// Lets the gateway ask this app for bound servers' tokens. Never shows UI.
    func answerGatewayTokenRequests() {
        guard let client = remoteCalls as? GatewayClient else { return }
        let signIn = accountSignIn
        client.answerTokenRequests { request in
            await signIn.answer(request)
        }
    }
}
