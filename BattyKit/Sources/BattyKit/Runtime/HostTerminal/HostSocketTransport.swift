// HostSocketTransport.swift

import Foundation
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostSocketTransport")

/// A Terminal Session BattyHost owns, reached through ``HostClient``. Quitting
/// the app leaves it running; `close` ends it.
nonisolated final class HostSocketTransport: TerminalTransport, @unchecked Sendable {
    let keepsRunningAfterQuit = true
    var keepsAllInput: Bool { client.helperKeepsAllInput }

    private let client: HostClient
    private let lock = NSLock()
    private var sessionID: UUID?
    private var events: (@Sendable (TransportEvent) -> Void)?
    private var pid: Int32?
    /// A restored Tab's Terminal Session id, known before `attach` binds
    /// it, so closing a Tab that was never shown still ends its shell.
    private var restoredSessionID: UUID?

    init(client: HostClient, restoredSessionID: UUID? = nil) {
        self.client = client
        self.restoredSessionID = restoredSessionID
    }

    /// Known once the helper has reported it.
    var shellPID: pid_t? {
        lock.withLock { pid }
    }

    func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void) {
        bind(sessionID, events)
        let metadata = HostClientPlacement(spec: spec).encoded()
        client.send(.create(HostCreate(sessionID: sessionID, spec: spec, xpixel: xpixel, ypixel: ypixel, clientMetadata: metadata))) { [client] in
            logger.notice("create not sent session=\(sessionID, privacy: .public) helper status=\(String(describing: client.currentStatus), privacy: .public)")
            events(.unavailable("Couldn't reach the terminal helper."))
        }
    }

    func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void) {
        bind(sessionID, events)
        client.send(.attach(sessionID: sessionID)) { [client] in
            logger.notice("attach not sent session=\(sessionID, privacy: .public) helper status=\(String(describing: client.currentStatus), privacy: .public)")
            events(.unavailable("Couldn't reach the terminal helper."))
        }
    }

    func sendInput(_ data: Data) {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.sendInput(data, to: id)
    }

    func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.send(.resize(HostResize(sessionID: id, cols: cols, rows: rows, xpixel: xpixel, ypixel: ypixel)))
    }

    func close() {
        let restored = lock.withLock { restoredSessionID }
        guard let id = unbind() ?? restored else { return }
        client.send(.close(sessionID: id))
    }

    func detach() {
        guard let id = unbind() else { return }
        client.send(.detach(sessionID: id))
    }

    func forget() {
        guard let id = lock.withLock({ sessionID }) else { return }
        client.send(.forget(sessionID: id))
    }

    private func bind(_ id: UUID, _ events: @escaping @Sendable (TransportEvent) -> Void) {
        lock.withLock {
            sessionID = id
            self.events = events
        }
        client.register(id, handler: { [weak self] in self?.handle($0) }, onLink: { [weak self] in self?.handle($0) })
    }

    private func unbind() -> UUID? {
        let id: UUID? = lock.withLock {
            defer {
                sessionID = nil
                events = nil
                restoredSessionID = nil
                // No `.exited` arrives any more.
                pid = nil
            }
            return sessionID
        }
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

    /// Not after `unbind`, which can run while a message is handled.
    private func reportPID(_ pid: Int32?) {
        lock.withLock {
            if sessionID != nil { self.pid = pid }
        }
    }

    func handle(_ message: HostMessage) {
        guard let events = lock.withLock({ self.events }) else { return }
        switch message {
        case .created(_, let pid, _):
            reportPID(pid)
        case .attached(let info):
            let exited = if case .exited = info.state { true } else { false }
            reportPID(exited ? nil : info.pid)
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
nonisolated struct HostClientPlacement: Codable, Sendable, Equatable {
    var paneID: UUID?
    var sessionID: UUID?

    init(paneID: UUID?, sessionID: UUID?) {
        self.paneID = paneID
        self.sessionID = sessionID
    }

    /// From the `BATTY_PANE_ID`/`BATTY_SESSION_ID` the spec already carries.
    init(spec: SpawnSpec) {
        self.init(paneID: spec.env["BATTY_PANE_ID"].flatMap(UUID.init(uuidString:)), sessionID: spec.env["BATTY_SESSION_ID"].flatMap(UUID.init(uuidString:)))
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data?) -> HostClientPlacement? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(HostClientPlacement.self, from: data)
    }
}
