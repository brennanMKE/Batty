// HostSocketTransport.swift

import Foundation
import HostProtocol
import OSLog
import BattyXPCCore
import BattyServe
import BattySystemSupport
import BattyPaneModel
import PTYShim
import BattyCLICore

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostSocketTransport")

/// A Terminal Session BattyHost owns, reached through ``HostClient``. Quitting
/// the app leaves it running; `close` ends it.
nonisolated package final class HostSocketTransport: TerminalTransport, @unchecked Sendable {
    package let keepsRunningAfterQuit = true
    package var keepsAllInput: Bool { client.helperKeepsAllInput }

    private let client: HostClient
    /// Held while a start, an attach, a close or a detach queues its messages
    /// too, so an overlapping one can't put its own between them. The client
    /// only queues, and calls back later from its queue.
    private let lock = NSLock()
    private var sessionID: UUID?
    private var events: (@Sendable (TransportEvent) -> Void)?
    private var pid: Int32?
    private var lastPID: Int32?
    /// A restored Tab's Terminal Session id, known before `attach` binds
    /// it, so closing a Tab that was never shown still ends its shell.
    private var restoredSessionID: UUID?
    /// Closed or detached: a late start or attach does nothing.
    private var ended = false

    package init(client: HostClient, restoredSessionID: UUID? = nil) {
        self.client = client
        self.restoredSessionID = restoredSessionID
    }

    /// Known once the helper has reported it.
    package var shellPID: pid_t? {
        lock.withLock { pid }
    }

    package var startedPID: pid_t? {
        lock.withLock { lastPID }
    }

    package func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void) {
        let metadata = HostClientPlacement(spec: spec).encoded()
        open(sessionID, events, with: .create(HostCreate(sessionID: sessionID, spec: spec, xpixel: xpixel, ypixel: ypixel, clientMetadata: metadata)), named: "create")
    }

    package func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void) {
        open(sessionID, events, with: .attach(sessionID: sessionID), named: "attach")
    }

    package func sendInput(_ data: Data) {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.sendInput(data, to: id)
    }

    package func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.send(.resize(HostResize(sessionID: id, cols: cols, rows: rows, xpixel: xpixel, ypixel: ypixel)))
    }

    package func close() {
        lock.withLock {
            let restored = restoredSessionID
            guard let id = endLocked() ?? restored else { return }
            client.send(.close(sessionID: id))
        }
    }

    package func detach() {
        lock.withLock {
            guard let id = endLocked() else { return }
            client.send(.detach(sessionID: id))
        }
    }

    package func forget() {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.send(.forget(sessionID: id))
    }

    private func open(_ id: UUID, _ events: @escaping @Sendable (TransportEvent) -> Void, with message: HostMessage, named name: String) {
        lock.withLock {
            guard !ended else { return }
            sessionID = id
            self.events = events
            client.register(id, handler: { [weak self] in self?.handle($0) }, onLink: { [weak self] in self?.handle($0) })
            client.send(message) { [client] in
                logger.notice("\(name, privacy: .public) not sent session=\(id, privacy: .public) helper status=\(String(describing: client.currentStatus), privacy: .public)")
                events(.unavailable("Couldn't reach the terminal helper."))
            }
        }
    }

    /// The Terminal Session this transport had started or attached.
    private func endLocked() -> UUID? {
        ended = true
        let id = sessionID
        sessionID = nil
        events = nil
        restoredSessionID = nil
        // No `.exited` arrives any more.
        pid = nil
        if let id { client.unregister(id) }
        return id
    }

    private func handle(_ event: HostClient.LinkEvent) {
        guard let events = lock.withLock({ self.events }) else { return }
        switch event {
        case .reattaching: events(.reattaching)
        case .inputLost: events(.inputLost)
        }
    }

    /// Not after `endLocked`, which can run while a message is handled.
    private func reportPID(_ pid: Int32?) {
        lock.withLock {
            if sessionID != nil { self.pid = pid }
            if let pid { lastPID = pid }
        }
    }

    package func handle(_ message: HostMessage) {
        guard let events = lock.withLock({ self.events }) else { return }
        switch message {
        case .created(_, let pid, _):
            reportPID(pid)
        case .attached(let info):
            let exited = if case .exited = info.state { true } else { false }
            reportPID(exited ? nil : info.pid)
            if let missed = info.missedAlerts { events(.missedAlerts(missed)) }
            events(.attached)
        case .output(_, let bytes):
            events(.output(bytes))
        case .snapshot(_, let bytes):
            events(.snapshot(bytes))
        case .exited(let exited):
            lock.withLock { pid = nil }
            events(.exited(status: exited.status, runtimeMilliseconds: exited.runtimeMilliseconds))
        case .error(let error) where error.code == .inputRefused:
            events(.inputRefused)
        case .error(let error):
            logger.error("helper error for a terminal: \(error.message, privacy: .public)")
            lock.withLock { pid = nil }
            events(.failed(error.message))
        default:
            break
        }
    }
}

/// Where a Terminal Session's Tab lived, as `clientMetadata` in the helper.
/// The restore pass uses it for a Terminal Session the layout snapshot
/// doesn't list (one created just before a crash): it goes back into its
/// Pane, or its Session, or a new Session with the same id.
nonisolated package struct HostClientPlacement: Codable, Sendable, Equatable {
    package var paneID: UUID?
    package var sessionID: UUID?

    package init(paneID: UUID?, sessionID: UUID?) {
        self.paneID = paneID
        self.sessionID = sessionID
    }

    /// From the `BATTY_PANE_ID`/`BATTY_SESSION_ID` the spec already carries.
    package init(spec: SpawnSpec) {
        self.init(paneID: spec.env["BATTY_PANE_ID"].flatMap(UUID.init(uuidString:)), sessionID: spec.env["BATTY_SESSION_ID"].flatMap(UUID.init(uuidString:)))
    }

    package func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    package static func decode(_ data: Data?) -> HostClientPlacement? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(HostClientPlacement.self, from: data)
    }
}
