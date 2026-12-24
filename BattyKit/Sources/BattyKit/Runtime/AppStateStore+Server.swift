// AppStateStore+Server.swift

import BattyXPCCore
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+Server")

public enum ServerXPCError: Error, Equatable, Sendable {
    case invalidPort
    case noPane
    case unknownPane
    case unknownServer
    case cannotRestart
    case stopRefused(String)
    case notADirectory(String)
    case portInUse(Int)
    case alreadyServing(root: String, port: Int)
    case bindFailed(String)
    case nothingListening(Int)
    case portShared(Int)
    case notManaged
    case managedServer
    case tailnet(String)
    case photonNotInstalled
    case ambiguousName(String, [UUID])
    /// `holder` is nil for a program of another user; `listedPort` is the
    /// listed server that `holder` belongs to.
    case portTaken(port: Int, holder: ServerPortHolder?, listedPort: Int?)
    case listedPortHeld(port: Int, name: String, holder: ServerPortHolder)
    case movedPort(listed: Int, listens: Int)
    case invalidURL(String)

    public var message: String {
        switch self {
        case .invalidPort: return "port must be between 1 and 65535"
        case .noPane: return "no pane to target"
        case .unknownPane: return "unknown pane id"
        case .unknownServer: return "no server with that id or port"
        case .cannotRestart: return "this server has no command to restart"
        case .stopRefused(let reason): return "stop refused: \(reason)"
        case .notADirectory(let path): return "not a directory: \(path)"
        case .portInUse(let port): return "port \(port) is in use"
        case .alreadyServing(let root, let port): return "already serving \(ServerEntryDisplay.replyPath(root) ?? root) on port \(port); stop it first"
        case .bindFailed(let reason): return "could not listen on 127.0.0.1: \(reason)"
        case .nothingListening(let port): return "nothing of yours is listening on 127.0.0.1:\(port)"
        case .portShared(let port): return "port \(port) is held by a shared server Batty didn't start; stop that process, then run server start"
        case .notManaged: return "this server was shared, not started by Batty, so Batty won't signal it; use batty server unshare to remove it from the list"
        case .managedServer: return "Batty started this server; use batty server stop"
        case .tailnet(let message): return message
        case .photonNotInstalled: return PhotonInstall.notInstalledMessage
        case .portTaken(let port, let holder?, let listedPort?):
            return "port \(port) is already in use by \(holder.name) (pid \(holder.pid)), part of the server listed on port \(listedPort); stop that one first"
        case .portTaken(let port, let holder?, nil):
            return "port \(port) is already in use by \(holder.name) (pid \(holder.pid)); nothing was started. Use another port, or batty server share --port \(port) to list that server"
        case .portTaken(let port, nil, _):
            return "port \(port) is already in use by a program of another user; nothing was started. Use another port"
        case .listedPortHeld(let port, let name, let holder):
            return "port \(port) is listed for \(name), which Batty started, but \(holder.name) (pid \(holder.pid)) listens there; stop one of them first"
        case .movedPort(let listed, let listens):
            return "the server listed on port \(listed) listens on \(listens); use --port \(listed) or its id"
        case .invalidURL(let text):
            return "invalid url: \(text); give an http or https URL"
        case .ambiguousName(let name, let ids):
            return "\(ids.count) servers are named \(name); pass the id (\(ids.map(\.uuidString).joined(separator: ", ")))"
        }
    }
}

public struct ServerXPCResult {
    public let entry: ServerEntry
    public let created: Bool
    /// `share --tailnet` shared the server but not on the tailnet.
    public var tailnetError: String?
    /// Stop and restart replies carry the entry's stop signal; other replies
    /// never do, so a signal from an earlier restart can't leak into them.
    public var reportsStopSignal: Bool
    /// The Stop or Restart this verb asked for. Its value says why it failed.
    public var operation: Task<String?, Never>?

    public init(entry: ServerEntry, created: Bool, tailnetError: String? = nil, reportsStopSignal: Bool = false, operation: Task<String?, Never>? = nil) {
        self.reportsStopSignal = reportsStopSignal
        self.operation = operation
        self.entry = entry
        self.created = created
        self.tailnetError = tailnetError
    }
}

extension AppStateStore {
    // MARK: - Lookup

    func locate(paneID: UUID) -> (WindowRuntime, SessionRuntime)? {
        for window in windows {
            if let session = window.sessions.first(where: { $0.tree.allPanes.contains { $0.id == paneID } }) {
                return (window, session)
            }
        }
        return nil
    }

    /// The terminal Pane `id`, in any window.
    func terminalPane(id: UUID) -> PaneRuntime? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.id == id && $0.kind == .terminal }) { return pane }
            }
        }
        return nil
    }

    func tabRuntime(id: UUID) -> TabRuntime? {
        for window in windows {
            for session in window.sessions {
                for pane in session.tree.allPanes where pane.kind == .terminal {
                    if let tab = pane.tabs.first(where: { $0.id == id }) { return tab }
                }
            }
        }
        return nil
    }

    /// The terminal Pane holding `tabID`.
    func paneID(holdingTab tabID: UUID) -> UUID? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.kind == .terminal && $0.tabs.contains { $0.id == tabID } }) {
                    return pane.id
                }
            }
        }
        return nil
    }

    func resolveCallingPane(_ paneID: UUID?) -> Result<(WindowRuntime, SessionRuntime, UUID), ServerXPCError> {
        guard let target = paneID ?? focusedPaneIDFallback() else { return .failure(.noPane) }
        guard let (window, session) = locate(paneID: target) else { return .failure(.unknownPane) }
        return .success((window, session, target))
    }

    static func validPort(_ port: Int) -> UInt16? {
        (1...65535).contains(port) ? UInt16(port) : nil
    }

    func direction(for split: ServerSplit?) -> SplitDirection {
        split == .down ? .vertical : .horizontal
    }

    // MARK: - Building Panes

    func terminalBackend(tabID: UUID, command: String, workingDirectory: String?, spawnBaseline: ShellSpawnBaseline) -> TerminalTabServerBackend {
        TerminalTabServerBackend(tabID: tabID, command: command, workingDirectory: workingDirectory, spawnBaseline: spawnBaseline) { [weak self] id in
            self?.tabRuntime(id: id).map { TabRuntimeServerTerminalSink(tab: $0) }
        }
    }

    /// A new terminal Pane split from `anchorPaneID`, focus unchanged.
    func makeServerTerminal(from anchorPaneID: UUID, direction: SplitDirection, workingDirectory: String?, title: String? = nil) -> (paneID: UUID, tab: TabRuntime, spawnBaseline: ShellSpawnBaseline)? {
        guard let (window, session) = locate(paneID: anchorPaneID) else { return nil }
        let focused = session.tree.focusedPaneID
        let tab = TabRuntime(titleOverride: title, workingDirectory: workingDirectory)
        let isSessionSelected = window.selectedSessionID == session.id && window.isWindowVisible
        guard let pane = session.tree.splitPane(id: anchorPaneID, direction: direction, tabs: [tab], isSessionSelected: isSessionSelected) else { return nil }
        session.tree.focusedPaneID = focused
        let event = WatchEventPayload(type: "pane_split", sessionID: session.id, targetPaneID: pane.id)
        AppEventWatcher.shared.send(eventType: event.type, payload: event)
        return (pane.id, tab, tab.spawnBaseline)
    }

    /// A terminal backend in a new terminal Pane split from the entry's
    /// anchor, or from the focused Pane once the anchor is gone.
    private func makeAnchoredTerminalBackend(for entry: ServerEntry, command: String, workingDirectory: String?) -> TerminalTabServerBackend? {
        let anchor = entry.anchorPaneID.flatMap { locate(paneID: $0) != nil ? $0 : nil } ?? focusedPaneIDFallback()
        guard let anchor, let (_, tab, spawnBaseline) = makeServerTerminal(from: anchor, direction: .horizontal, workingDirectory: workingDirectory, title: entry.customName) else { return nil }
        return terminalBackend(tabID: tab.id, command: command, workingDirectory: workingDirectory, spawnBaseline: spawnBaseline)
    }

    func registerServer(port: UInt16, url: URL?, backend: ServerBackend, anchorPaneID: UUID?) -> ServerEntry {
        let entry = makeServerEntry(port, url, backend)
        entry.anchorPaneID = anchorPaneID
        entry.makeTerminalBackend = { [weak self, weak entry] command, workingDirectory in
            guard let self, let entry else { return nil }
            return self.makeAnchoredTerminalBackend(for: entry, command: command, workingDirectory: workingDirectory)
        }
        entry.onListenerChange = { [weak self] entry, pid in
            self?.serverListenerChanged(entry, pid: pid)
        }
        entry.onStopped = { [weak self] entry, closingTerminal in
            self?.serverStopped(entry, closingTerminal: closingTerminal)
        }
        servers.register(entry)
        tailnet.refreshStatusIfStale()
        return entry
    }

    // MARK: - Process Status Pane

    func processStatusContent(paneID: UUID) -> ProcessStatusPaneContent? {
        for window in windows {
            for session in window.sessions {
                if let pane = session.tree.allPanes.first(where: { $0.id == paneID }) {
                    return pane.content as? ProcessStatusPaneContent
                }
            }
        }
        return nil
    }

    /// The entry's Process Status Pane, retargeted to `pid`, or a new one
    /// split from `anchor` with focus unchanged. Nil when no Pane resolves.
    @discardableResult
    func ensureProcessStatusPane(for entry: ServerEntry, pid: pid_t, anchor: UUID?, direction: SplitDirection) -> UUID? {
        if let id = entry.processStatusPaneID, let content = processStatusContent(paneID: id) {
            if content.target != .pinned(pid) {
                content.retarget(to: .pinned(pid))
                entry.processStatusPinnedPid = pid
            }
            return id
        }
        entry.processStatusPaneID = nil
        guard let anchor, let (_, session) = locate(paneID: anchor) else { return nil }
        let focused = session.tree.focusedPaneID
        guard let id = splitPane(id: anchor, direction: direction, kind: .processStatus, processStatusPid: pid) else { return nil }
        session.tree.focusedPaneID = focused
        entry.processStatusPaneID = id
        entry.processStatusPinnedPid = pid
        return id
    }

    /// Runs from the entry's tick. Retargets an open Process Status Pane;
    /// opens one only on a started server's first listener, below its
    /// terminal Pane, and never reopens a Pane the user closed. Also
    /// re-checks `server wait` waiters, since a shared server's name comes
    /// from its listener's command line.
    func serverListenerChanged(_ entry: ServerEntry, pid: pid_t) {
        servers.noteEntriesChanged()
        if entry.opensBrowserOnFirstListener {
            entry.opensBrowserOnFirstListener = false
            openURLInBrowser(entry.url)
        }
        if let id = entry.processStatusPaneID, let content = processStatusContent(paneID: id) {
            if content.target != .pinned(pid) {
                content.retarget(to: .pinned(pid))
                entry.processStatusPinnedPid = pid
            }
            return
        }
        guard entry.wantsProcessStatus else { return }
        entry.wantsProcessStatus = false
        let terminal = serverTerminalTabID(entry).flatMap(paneID(holdingTab:))
        let anchor = terminal ?? entry.anchorPaneID.flatMap { locate(paneID: $0) != nil ? $0 : nil }
        ensureProcessStatusPane(for: entry, pid: pid, anchor: anchor, direction: .vertical)
    }

    /// Runs from a successful Stop's task (event origin). Closes the
    /// Process Status Pane Batty opened while it still watches the pid
    /// Batty pinned, and with `closingTerminal` the terminal Tab.
    /// Never closes a Session's only Pane.
    func serverStopped(_ entry: ServerEntry, closingTerminal: Bool) {
        var closed = ServerStopClosures()
        entry.wantsProcessStatus = false
        if let id = closeServerProcessStatusPane(entry) { closed.paneIDs.append(id) }
        let terminalTabID = (entry.backend as? TerminalTabServerBackend)?.tabID
        let bells = bellFeed.rowCounts(matchingTabIDs: terminalTabID.map { [$0] } ?? [])
        if closingTerminal, let tabID = terminalTabID,
           let paneID = paneID(holdingTab: tabID), let (_, session) = locate(paneID: paneID),
           let pane = session.tree.allPanes.first(where: { $0.id == paneID }),
           pane.tabs.count > 1 || session.tree.allPanes.count > 1,
           case .closed(let paneClosed, _) = closeTabForXPC(id: tabID, force: true) {
            closed.tabIDs.append(tabID)
            closed.removedBellCount = bells.total
            closed.removedUnreadBellCount = bells.unread
            if paneClosed { closed.paneIDs.append(paneID) }
        }
        entry.closedOnStop = closed
        logger.info("server stop: server \(entry.id, privacy: .public) closed panes=\(closed.paneIDs.count, privacy: .public) tabs=\(closed.tabIDs.count, privacy: .public)")
    }

    /// Runs from `ServerRegistry.onRemove` (unshare, Remove from List, a
    /// crash, a self-exit, a closed terminal, or after a Stop). Closes the
    /// Process Status Pane under the same guards as Stop; after a
    /// successful Stop the Pane is already closed, so this does nothing.
    func serverRemoved(_ entry: ServerEntry) {
        entry.wantsProcessStatus = false
        guard let id = closeServerProcessStatusPane(entry) else { return }
        entry.closedOnRemove = id
        logger.info("server removed: server \(entry.id, privacy: .public) closed its Process Status Pane")
    }

    /// Closes the Process Status Pane Batty opened while it still watches
    /// the pid Batty pinned, and never a Session's only Pane.
    private func closeServerProcessStatusPane(_ entry: ServerEntry) -> UUID? {
        guard let id = entry.processStatusPaneID, let content = processStatusContent(paneID: id),
              let pinned = entry.processStatusPinnedPid, content.target == .pinned(pinned),
              let (_, session) = locate(paneID: id), session.tree.allPanes.count > 1,
              closeNonTerminalPane(id: id) == .closed else { return nil }
        entry.processStatusPaneID = nil
        return id
    }

    // MARK: - Verbs

    /// An http or https URL with a host, for `--url`; nil when none is given.
    static func serverURL(_ text: String?) throws(ServerXPCError) -> URL? {
        guard let text else { return nil }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
            throw .invalidURL(text)
        }
        return url
    }

    /// Why `server start` must not type its command: another program holds
    /// the port. Nothing suspends between this answer and the start.
    func checkPort(start request: ServerStartRequest) async -> ServerXPCError? {
        do { _ = try Self.serverURL(request.url) } catch { return error }
        return await checkPort(request.port, entry: { [servers] in Self.validPort(request.port).flatMap(servers.entry(port:)) })
    }

    /// The same for `server restart`.
    func checkPort(restart request: ServerControlRequest) async -> ServerXPCError? {
        guard case .success(let entry) = resolveServer(request) else { return nil }
        return await checkPort(Int(entry.port), entry: { entry })
    }

    private func checkPort(_ rawPort: Int, entry find: () -> ServerEntry?) async -> ServerXPCError? {
        guard let port = Self.validPort(rawPort) else { return nil }
        let listeners = await serverPortScanner.listeners(port: port)
        let entry = find()
        // Shared servers and `server serve` have refusals of their own.
        if let entry, entry.backend.kind != .terminal || entry.served != nil { return nil }
        guard let first = listeners.first else {
            // An entry's own server may run as another user.
            guard entry == nil, case .answered = await serverPortProbe.probe(URL(string: "http://127.0.0.1:\(port)/")!), find() == nil else { return nil }
            return .portTaken(port: rawPort, holder: nil, listedPort: nil)
        }
        if entry?.ownListener(among: listeners) != nil { return nil }
        let owner = servers.entries.first { $0 !== entry && $0.port != port && $0.backend.kind == .terminal && $0.ownListener(among: [first]) != nil }
        let holder = ServerPortHolder(pid: first, name: ServerEntryDisplay.holderName(serverCommandLine(first)))
        return .portTaken(port: rawPort, holder: holder, listedPort: owner.map { Int($0.port) })
    }

    public func startServerForXPC(_ request: ServerStartRequest) -> Result<ServerXPCResult, ServerXPCError> {
        guard let port = Self.validPort(request.port) else { return .failure(.invalidPort) }
        let url: URL?
        do { url = try Self.serverURL(request.url) } catch { return .failure(error) }
        let resolved = resolveCallingPane(request.paneID)
        guard case .success(let (_, _, callingPaneID)) = resolved else {
            if case .failure(let error) = resolved { return .failure(error) }
            return .failure(.noPane)
        }
        let cwd = request.workingDirectory
        let direction = direction(for: request.split)

        if let entry = servers.entry(port: port) {
            var operation: Task<String?, Never>?
            if let inApp = entry.backend as? InAppStaticServerBackend {
                return .failure(.alreadyServing(root: inApp.root, port: Int(port)))
            }
            if let served = entry.served, served.engine == .photon {
                return .failure(.alreadyServing(root: served.root, port: Int(port)))
            }
            if let backend = entry.backend as? TerminalTabServerBackend, backend.isAvailable {
                operation = entry.restart(replacing: ServerLaunch(command: request.command, workingDirectory: cwd))
            } else {
                if entry.backend.kind == .external, case .listening = entry.state {
                    return .failure(.portShared(Int(port)))
                }
                if let (_, tab, spawnBaseline) = makeServerTerminal(from: callingPaneID, direction: direction, workingDirectory: cwd, title: request.name ?? entry.customName) {
                    entry.anchorPaneID = callingPaneID
                    entry.replaceBackend(terminalBackend(tabID: tab.id, command: request.command, workingDirectory: cwd, spawnBaseline: spawnBaseline))
                }
            }
            apply(request.name, processView: request.processView, to: entry)
            if let url { entry.updateURL(url) }
            servers.noteEntriesChanged()
            logger.info("server start: reused server \(entry.id, privacy: .public) for port \(port, privacy: .public)")
            return .success(ServerXPCResult(entry: entry, created: false, operation: operation))
        }

        guard let (_, tab, spawnBaseline) = makeServerTerminal(from: callingPaneID, direction: direction, workingDirectory: cwd, title: request.name) else {
            return .failure(.unknownPane)
        }
        let backend = terminalBackend(tabID: tab.id, command: request.command, workingDirectory: cwd, spawnBaseline: spawnBaseline)
        let entry = registerServer(port: port, url: url, backend: backend, anchorPaneID: callingPaneID)
        apply(request.name, processView: request.processView, to: entry)
        servers.noteEntriesChanged()
        entry.startBackend()
        logger.info("server start: server \(entry.id, privacy: .public) port \(port, privacy: .public)")
        return .success(ServerXPCResult(entry: entry, created: true))
    }

    /// A new `name` also retitles the terminal Tab, unless the user renamed
    /// it to something other than the previous name.
    private func apply(_ name: String?, processView: Bool?, to entry: ServerEntry) {
        if let name, entry.customName != name {
            if let tab = serverTerminalTabID(entry).flatMap(tabRuntime(id:)),
               tab.titleOverride == nil || tab.titleOverride == entry.customName {
                renameTab(tab, to: name)
            }
            entry.customName = name
        }
        entry.wantsProcessStatus = processView != false
    }

    public func shareServerForXPC(_ request: ServerShareRequest) async -> Result<ServerXPCResult, ServerXPCError> {
        guard let port = Self.validPort(request.port) else { return .failure(.invalidPort) }
        let url: URL?
        do { url = try Self.serverURL(request.url) } catch { return .failure(error) }
        let listeners = await serverPortScanner.listeners(port: port)
        guard var pid = listeners.first else {
            return .failure(.nothingListening(request.port))
        }
        let entry: ServerEntry
        let created: Bool
        if let existing = servers.entry(port: port) {
            if existing.backend.kind == .terminal {
                if let own = existing.ownListener(among: listeners) {
                    pid = own
                } else if existing.isShellKnown {
                    let holder = ServerPortHolder(pid: pid, name: ServerEntryDisplay.holderName(serverCommandLine(pid)))
                    return .failure(.listedPortHeld(port: request.port, name: ServerEntryDisplay.name(for: existing), holder: holder))
                }
            }
            entry = existing
            created = false
            if let url { entry.updateURL(url) }
        } else {
            entry = registerServer(port: port, url: url, backend: ExternalProcessServerBackend(), anchorPaneID: request.paneID)
            entry.startBackend()
            entry.adoptListener(pid)
            created = true
        }
        if let name = request.name, entry.customName != name { entry.customName = name }
        servers.noteEntriesChanged()
        if request.processView != false {
            let anchor = request.paneID.flatMap { locate(paneID: $0) != nil ? $0 : nil } ?? focusedPaneIDFallback()
            ensureProcessStatusPane(for: entry, pid: pid, anchor: anchor, direction: direction(for: request.split))
        }
        logger.info("server share: server \(entry.id, privacy: .public) port \(port, privacy: .public) created=\(created, privacy: .public)")
        var result = ServerXPCResult(entry: entry, created: created)
        if request.tailnet == true, case .failure(let error) = await tailnet.share(entry: entry).value {
            result.tailnetError = error.message
        }
        return .success(result)
    }

    public func tailnetServerForXPC(_ request: ServerTailnetRequest) async -> Result<ServerXPCResult, ServerXPCError> {
        let control = ServerControlRequest(paneID: request.paneID, serverID: request.serverID, port: request.port)
        let resolved = resolveServer(control)
        guard case .success(let entry) = resolved else {
            if case .failure(let error) = resolved { return .failure(error) }
            return .failure(.unknownServer)
        }
        if request.off == true {
            if case .failure(let error) = await tailnet.unshare(port: entry.port, entry: entry, reportForeign: true).value {
                return .failure(.tailnet(error.message))
            }
        } else if case .failure(let error) = await tailnet.share(entry: entry).value {
            return .failure(.tailnet(error.message))
        }
        return .success(ServerXPCResult(entry: entry, created: false))
    }

    public func unshareServerForXPC(_ request: ServerControlRequest) -> Result<ServerXPCResult, ServerXPCError> {
        resolveServer(request).flatMap { entry in
            guard entry.backend.kind == .external else { return .failure(.managedServer) }
            servers.remove(id: entry.id)
            return .success(ServerXPCResult(entry: entry, created: false))
        }
    }

    public func listServersForXPC() -> Result<ServerListReply, ServerXPCError> {
        return .success(ServerListReply(servers: servers.entries.map(serverListItem)))
    }

    /// What `server wait` matches (#0756): an id that exists now, a port, or
    /// the display name `server list` shows. Either of the last two may
    /// match a server that doesn't exist yet.
    public func serverWaitMatcher(_ request: ServerWaitRequest) -> Result<(ServerEntry) -> Bool, ServerXPCError> {
        if let id = request.serverID {
            guard servers.entry(id: id) != nil else { return .failure(.unknownServer) }
            return .success { $0.id == id }
        }
        if let rawPort = request.port {
            guard let port = Self.validPort(rawPort) else { return .failure(.invalidPort) }
            return .success { $0.port == port }
        }
        if let name = request.name {
            return .success { ServerEntryDisplay.name(for: $0) == name }
        }
        return .failure(.unknownServer)
    }

    /// The tracked server whose terminal Tab is `tabID`.
    public func serverEntry(terminalTabID tabID: UUID) -> ServerEntry? {
        servers.entries.first { ($0.backend as? TerminalTabServerBackend)?.tabID == tabID }
    }

    private func resolveServer(_ request: ServerControlRequest) -> Result<ServerEntry, ServerXPCError> {
        if let id = request.serverID {
            guard let entry = servers.entry(id: id) else { return .failure(.unknownServer) }
            return .success(entry)
        }
        guard let rawPort = request.port else { return .failure(.unknownServer) }
        guard let port = Self.validPort(rawPort) else { return .failure(.invalidPort) }
        guard let entry = servers.entry(port: port) else {
            if let moved = servers.entries.first(where: { $0.otherPorts.contains(port) }) {
                return .failure(.movedPort(listed: Int(moved.port), listens: rawPort))
            }
            return .failure(.unknownServer)
        }
        return .success(entry)
    }

    private func resolveManagedServer(_ request: ServerControlRequest) -> Result<ServerEntry, ServerXPCError> {
        resolveServer(request).flatMap { entry in
            entry.backend.kind == .external ? .failure(.notManaged) : .success(entry)
        }
    }

    public func stopServerForXPC(_ request: ServerControlRequest) -> Result<ServerXPCResult, ServerXPCError> {
        resolveManagedServer(request).map { entry in
            let operation = entry.stop(closingTerminal: request.closeTerminal == true)
            return ServerXPCResult(entry: entry, created: false, reportsStopSignal: true, operation: operation)
        }
    }

    public func restartServerForXPC(_ request: ServerControlRequest) -> Result<ServerXPCResult, ServerXPCError> {
        resolveManagedServer(request).flatMap { entry in
            if let reason = entry.stopRefusal { return .failure(.stopRefused(reason)) }
            guard entry.canRestart else { return .failure(.cannotRestart) }
            let operation = entry.restart()
            return .success(ServerXPCResult(entry: entry, created: false, reportsStopSignal: true, operation: operation))
        }
    }

    // MARK: - Servers list actions (event origin)

    public func copyServerURL(_ entry: ServerEntry) {
        copyToPasteboard(entry.url.absoluteString)
    }

    public func copyServerTailnetURL(_ entry: ServerEntry) {
        guard let url = entry.tailnetURL else { return }
        copyToPasteboard(url.absoluteString)
    }

    public func shareServerOnTailnet(_ entry: ServerEntry) {
        _ = tailnet.share(entry: entry)
    }

    public func stopSharingServerOnTailnet(_ entry: ServerEntry) {
        _ = tailnet.unshare(port: entry.port, entry: entry)
    }

    public func openServerInBrowser(_ entry: ServerEntry) {
        openURLInBrowser(entry.url)
    }

    public func openServerTailnetURLInBrowser(_ entry: ServerEntry) {
        guard let url = entry.tailnetURL else { return }
        openURLInBrowser(url)
    }

    /// The terminal Tab running the server's command, when it still exists.
    public func serverTerminalTabID(_ entry: ServerEntry) -> UUID? {
        guard let backend = entry.backend as? TerminalTabServerBackend, backend.isAvailable else { return nil }
        return backend.tabID
    }

    /// Removes a shared server from the list; signals nothing.
    public func unshareServer(_ entry: ServerEntry) {
        guard entry.backend.kind == .external else { return }
        servers.remove(id: entry.id)
    }

    public func showServerTerminal(_ entry: ServerEntry) {
        guard let tabID = serverTerminalTabID(entry) else { return }
        revealTab(id: tabID, from: nil)
    }

    private func wireState(_ entry: ServerEntry) -> (state: ServerState, pid: Int32?, exitCode: Int?) {
        switch entry.state {
        case _ where entry.backend is InProcessServerBackend:
            return ((entry.backend as? InProcessServerBackend)?.isServing == true ? .listening : .stopped, entry.listenerPid, nil)
        case .starting: return (.starting, entry.listenerPid, nil)
        case .listening(let listener): return (.listening, listener ?? entry.listenerPid, nil)
        case .stopping: return (.stopping, entry.listenerPid, nil)
        case .stopped(let code, _): return (.stopped, entry.listenerPid, code)
        case .crashed(let code): return (.crashed, entry.listenerPid, code)
        }
    }

    private func liveProcessPaneID(_ entry: ServerEntry) -> UUID? {
        entry.processStatusPaneID.flatMap { processStatusContent(paneID: $0) != nil ? $0 : nil }
    }

    public func serverListItem(_ entry: ServerEntry) -> ServerListItem {
        let wire = wireState(entry)
        let tabID = (entry.backend as? TerminalTabServerBackend)?.tabID
        let terminalPaneID = tabID.flatMap(paneID(holdingTab:))
        let processPaneID = liveProcessPaneID(entry)
        let sessionID = owningSessionID(entry, terminalPaneID: terminalPaneID, processPaneID: processPaneID)
        var item = ServerListItem(
            serverID: entry.id, name: ServerEntryDisplay.name(for: entry), port: Int(entry.port),
            kind: ServerEntryDisplay.kind(for: entry), state: wire.state, url: entry.url.absoluteString,
            tailnetURL: entry.tailnetURL?.absoluteString, pid: wire.pid,
            terminalPaneID: terminalPaneID, terminalTabID: tabID, processPaneID: processPaneID,
            engine: entry.served?.engine,
            sessionID: sessionID,
            httpStatus: answeredHTTPStatus(entry),
            command: serverCommand(entry),
            cwd: ServerEntryDisplay.replyPath(entry.backend.workingDirectory),
            root: ServerEntryDisplay.replyPath(entry.served?.root ?? (entry.backend as? InAppStaticServerBackend)?.root),
            startedAt: entry.startedAt.formatted(Date.ISO8601FormatStyle())
        )
        item.listenerSource = entry.listenerSource
        item.portHolder = entry.portHolder
        item.otherPorts = wireOtherPorts(entry)
        item.commandPending = isCommandPending(entry)
        return item
    }

    private func wireOtherPorts(_ entry: ServerEntry) -> [Int]? {
        entry.otherPorts.isEmpty ? nil : entry.otherPorts.map(Int.init)
    }

    private func isCommandPending(_ entry: ServerEntry) -> Bool? {
        entry.state.isRunning && (entry.backend as? TerminalTabServerBackend)?.isWaitingToType == true ? true : nil
    }

    /// The wire reply for a server as it stands.
    public func serverReply(_ result: ServerXPCResult) -> ServerReply {
        let entry = result.entry
        let tabID = (entry.backend as? TerminalTabServerBackend)?.tabID
        let wire = wireState(entry)
        let processPaneID = liveProcessPaneID(entry)
        let terminalPaneID = tabID.flatMap(paneID(holdingTab:))
        let closedPaneIDs = entry.closedOnStop.paneIDs + (entry.closedOnRemove.map { [$0] } ?? [])
        var reply = ServerReply(
            serverID: entry.id, terminalPaneID: terminalPaneID, terminalTabID: tabID,
            url: entry.url.absoluteString, pid: wire.pid, state: wire.state, exitCode: wire.exitCode, created: result.created,
            root: ServerEntryDisplay.replyPath(entry.served?.root ?? (entry.backend as? InAppStaticServerBackend)?.root),
            name: ServerEntryDisplay.name(for: entry), kind: ServerEntryDisplay.kind(for: entry),
            processPaneID: processPaneID,
            tailnetURL: entry.tailnetURL?.absoluteString, tailnetError: result.tailnetError,
            engine: entry.served?.engine,
            processPanePending: processPaneID == nil && entry.wantsProcessStatus ? true : nil,
            closedPaneIDs: closedPaneIDs.isEmpty ? nil : closedPaneIDs,
            closedTabIDs: entry.closedOnStop.tabIDs.isEmpty ? nil : entry.closedOnStop.tabIDs,
            port: Int(entry.port),
            command: serverCommand(entry),
            cwd: ServerEntryDisplay.replyPath(entry.backend.workingDirectory),
            signal: result.reportsStopSignal ? entry.stopSignal.flatMap(ServerStopSignal.init(signalNumber:)) : nil,
            removedBellCount: entry.closedOnStop.tabIDs.isEmpty ? nil : entry.closedOnStop.removedBellCount,
            removedUnreadBellCount: entry.closedOnStop.tabIDs.isEmpty ? nil : entry.closedOnStop.removedUnreadBellCount,
            sessionID: owningSessionID(entry, terminalPaneID: terminalPaneID, processPaneID: processPaneID),
            httpStatus: answeredHTTPStatus(entry)
        )
        reply.listenerSource = entry.listenerSource
        reply.portHolder = entry.portHolder
        reply.otherPorts = wireOtherPorts(entry)
        reply.commandPending = isCommandPending(entry)
        return reply
    }

    private func owningSessionID(_ entry: ServerEntry, terminalPaneID: UUID?, processPaneID: UUID?) -> UUID? {
        [terminalPaneID, processPaneID, entry.anchorPaneID].lazy
            .compactMap { $0.flatMap { self.locate(paneID: $0)?.1.id } }.first
    }

    /// `httpStatus` outlives a later unanswered probe, so gate on `isResponding`.
    private func answeredHTTPStatus(_ entry: ServerEntry) -> Int? {
        entry.isResponding == true ? entry.httpStatus : nil
    }

    private func serverCommand(_ entry: ServerEntry) -> String? {
        entry.backend.command ?? entry.recoveredCommandLine
    }
}
