// AppStateStore+ProgramViews.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramViews")

/// `pane.split`: a program in a remote terminal opens a view beside it, at once, as a local
/// `pane split --view` does. The view reads the asking Tab's server and never this Mac: the server
/// comes from the Tab, nothing in the request can name another, and what can't be read there
/// opens nothing. The program is told the Pane's id and nothing that the view shows.
extension AppStateStore {
    func prepareProgramView(_ split: ChannelPaneSplit, at location: WindowRuntime.BellLocation) -> ProgramChangePreparation {
        guard let remote = location.tab.remote, let askingID = remote.terminalID else { return .failed("the terminal isn't connected") }
        let server = remote.server
        guard ReadFromMenu.serverKinds.contains(split.view), split.view.isOffered(flags: featureFlags) else { return .invalid("view") }
        if let predicate = split.predicate, LogsPaneOptions.ruleError(predicate: predicate, level: split.level ?? .default) != nil {
            return .invalid("predicate")
        }
        guard let place = programPlace(split.pane, forTab: false, at: location) else { return .invalid("pane") }
        guard remoteViewsGateOpen else { return .failed("Batty can't show views of \(server.name) now") }
        if split.isUnique, let found = visibleView(split.view, ofServer: server.pin, in: location.session) {
            return .unchanged(Self.programViewResult(found, created: false))
        }
        if let missing = Self.missingService(for: split.view, in: remoteServerDirectory.capabilities[server.pin]) {
            return .failed("\(server.name) doesn't offer \(missing)")
        }
        var folder = split.path
        if split.view == .gitStatus, folder == nil {
            folder = Self.serverFolder(of: place.tab.remote?.server.pin == server.pin ? place.tab : location.tab)
            guard let folder, ChannelRequest.isServerFolder(folder) else { return .invalid("path") }
        }

        let (tabID, clock) = (location.tab.id, remote.requestOffers.clock)
        let followed = place.tab.remote?.server.pin == server.pin ? place.tab.id : tabID
        return .perform { [weak self] finish in
            // In the same turn as the preparation, so the Tab is still where it was.
            guard let self, let window = windows.first(where: { $0.locate(tabID: tabID) != nil }) else { return finish(.failed(nil)) }
            if let seconds = programSplitWait(for: 1, pin: server.pin, clock: clock) { return finish(Self.tooManySplits(seconds)) }
            let tree = location.session.tree
            let content = programViewContent(split, folder: folder, server: server, following: followed, in: tree)
            guard let pane = tree.splitPane(
                id: place.pane.id, direction: split.direction == .vertical ? .vertical : .horizontal, kind: split.view,
                contentFactory: { _ in content }, source: .server(server), movesFocus: false,
                isSessionSelected: window.selectedSessionID == location.session.id && window.isWindowVisible) else { return finish(.failed(nil)) }
            (pane.openedFor, pane.programPredicate) = (askingID, split.predicate)
            noteProgramSplits(1, pin: server.pin, clock: clock)
            logger.notice("program view: tab=\(tabID, privacy: .public) opened \(split.view.rawValue, privacy: .public) pane=\(pane.id, privacy: .public) server=\(server.logLabel, privacy: .public)")
            finish(.ok(Self.programViewResult(pane.id, created: true), message: nil))
        }
    }

    /// Closes the view with this Pane id, if the requesting Tab's terminal opened it and it still
    /// reads that Tab's server. This Mac's own record decides. False for anything else, without
    /// saying what it is. It ends nothing on the server. Event-origin only.
    func closeProgramView(_ paneID: String, openedBy asking: TabRuntime) -> Bool {
        guard let id = UUID(uuidString: paneID), let askingID = asking.remote?.terminalID, let pin = asking.remote?.server.pin,
              let pane = windows.flatMap(\.sessions).flatMap(\.tree.allPanes).first(where: { $0.id == id }),
              pane.kind != .terminal, pane.openedFor == askingID, pane.source.server?.pin == pin,
              case .closed = closePane(id: id)
        else { return false }
        logger.notice("program view: tab=\(asking.id, privacy: .public) closed pane=\(id, privacy: .public)")
        return true
    }

    /// The live content, not yet set up. Every case names `server`.
    private func programViewContent(
        _ split: ChannelPaneSplit, folder: String?, server: RemoteServerRef, following tabID: UUID, in tree: SplitTree
    ) -> (any PaneContentLifecycle)? {
        let capabilities: @MainActor (String) -> [String]? = { [weak directory = remoteServerDirectory] in directory?.capabilities[$0] }
        switch split.view {
        case .gitStatus:
            return GitStatusPaneContent(directoryPath: folder ?? "~", server: server, data: remoteViewData, capabilities: capabilities)
        case .processStatus:
            return tree.serverProcessStatusContent(server, target: split.pid.map { .pinned($0) } ?? .followingTab(tabID), data: remoteViewData)
        case .systemMetrics:
            return SystemMetricsPaneContent(server: server, data: remoteViewData)
        case .logs:
            return LogsPaneContent(settings: LogsStreamSettings(predicate: split.predicate ?? "", level: split.level ?? .default),
                                   server: server, data: remoteViewData, capabilities: capabilities)
        case .terminal, .lmStudioDashboard, .storage, .unavailable:
            return RemoteViewUnavailablePaneContent(kind: split.view, server: server)
        }
    }

    /// As `findUniquePane`, but by the server's pin, since its name can change.
    private func visibleView(_ kind: PaneContentKind, ofServer pin: String, in session: SessionRuntime) -> UUID? {
        session.tree.visiblePanes.first { $0.kind == kind && $0.source.server?.pin == pin }?.id
    }

    private static func programViewResult(_ paneID: UUID, created: Bool) -> ChannelJSON? {
        try? ChannelJSON(encoding: ChannelPaneCreated(paneID: paneID, created: created))
    }

    /// The data service that the view needs and the server says it lacks. Nil also while the
    /// server's list isn't known: the view then says so itself.
    private static func missingService(for kind: PaneContentKind, in capabilities: [String]?) -> String? {
        guard let capabilities else { return nil }
        let needed: DataCapability
        switch kind {
        case .gitStatus: needed = DataCapability(name: DataServiceName.git, major: GitService.version)
        case .processStatus: needed = DataCapability(name: DataServiceName.processes, major: ProcessesService.version)
        case .systemMetrics: needed = DataCapability(name: DataServiceName.host, major: HostService.version)
        case .logs:
            return switch RemoteLogsSource.offer(capabilities) {
            case .macOS, .unknown: nil
            case .notOffered, .otherDialect: DataCapability(name: DataServiceName.logs, major: LogsService.version, dialect: LogDialect.macOS).description
            }
        case .terminal, .lmStudioDashboard, .storage, .unavailable: return nil
        }
        return capabilities.dataCapabilities.contains { $0.name == needed.name && $0.major == needed.major } ? nil : needed.description
    }
}
