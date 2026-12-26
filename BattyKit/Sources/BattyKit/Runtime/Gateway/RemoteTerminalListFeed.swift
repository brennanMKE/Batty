// RemoteTerminalListFeed.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalListFeed")

/// One server's terminal list as the server pushes it (Belfry's `terminals/1`).
/// It says when a list may be believed and which one is newer, and reads one
/// that is sure to be newer than what the user just did. The gateway keeps the
/// connection. Who gets no list asks the server itself.
///
/// Its events come from the subscription, a decoded list or the clock, on the
/// main actor, never inside a call to the feed other than `retryIfDue`,
/// `setMode` and `read`, which can find that the subscription is refused.
@MainActor
final class RemoteTerminalListFeed {
    /// How soon the server says that something changed.
    nonisolated enum Mode: Sendable, Equatable {
        /// Somebody looks at the list.
        case open
        case closed

        var params: TerminalsListParams {
            switch self {
            case .open: TerminalsListParams(interval: 2, activityInterval: 15)
            case .closed: TerminalsListParams(interval: 10, activityInterval: 300)
            }
        }

        var dataOpen: DataOpen {
            var open = TerminalsService.open
            open.params = try? JSONValue(encoding: params)
            return open
        }
    }

    /// Which of two lists of a server is newer, also between two feeds. The
    /// server's revisions start again when it does, so the connection comes first.
    nonisolated struct Order: Sendable, Comparable {
        var connection: Int
        var revision: UInt64

        static func < (a: Order, b: Order) -> Bool { (a.connection, a.revision) < (b.connection, b.revision) }
    }

    nonisolated struct List: Sendable, Equatable {
        var terminals: [TerminalInfo]
        /// The server's clock when it read them.
        var asOf: Date
        var order: Order
    }

    nonisolated enum Event: Sendable, Equatable {
        /// The first list of a connection follows.
        case live
        /// `onlyActivity`: since the last one only such things changed as a program
        /// changes all the time while it works, and only an open list shows.
        case list(List, onlyActivity: Bool)
        /// Nothing more comes for now, though it was live. `live` can follow.
        case lost
    }

    /// `terminals/1` in `ServerInfo.capabilities`.
    nonisolated static let capability = "\(DataServiceName.terminals)/\(TerminalsService.version)"
    nonisolated static let readLimit: Duration = .seconds(10)
    /// The wait after the server ended the subscription, for example because
    /// its list is larger than a message may be: it would end the next one too.
    nonisolated static let retryAfter: Duration = .seconds(600)

    private final class Opening {
        let mode: Mode
        var subscription: (any RemoteDataSubscription)?

        init(mode: Mode) { self.mode = mode }

        /// Nil without an answer.
        func request(_ name: String) async -> JSONValue? {
            try? await subscription?.request(DataRequest(name: name))
        }
    }

    private static var connections = 0

    /// The newest list came by this feed: the server needn't be asked for it.
    private(set) var isLive = false
    private(set) var mode: Mode
    private(set) var isPaused = false

    private let server: RemoteServerRef
    private let data: any RemoteDataSubscribing
    private let clock: any SchedulingClock
    private var onEvent: (@MainActor (Event) -> Void)?
    /// Nil after `cancel()`, and from an end to the next try.
    private var current: Opening?
    /// For another mode. It takes over with its first list, so that none is missed.
    private var next: Opening?
    /// Taken over from while a `read` on it waits for its answer.
    private var retired: Opening?
    private var endedAt: Duration?

    private var connection = 0
    private var revision: UInt64?
    /// The last list taken, and how many were.
    private var accepted: [TerminalInfo]?
    private var acceptedCount = 0
    /// Changes when the connection does. What was begun before it doesn't count.
    private var generation = 0
    /// The newest list that wasn't decoded yet.
    private var pending: Data?
    /// For tests to await.
    private(set) var decoding: Task<Void, Never>?
    /// The read that was sent, and the one after it: what a caller did since
    /// can be missing in the first one's answer.
    private var sentRead: Task<List?, Never>?
    private var queuedRead: Task<List?, Never>?

    /// Pushed lists wait until the server answered a `read`.
    var isReading: Bool { sentRead != nil || queuedRead != nil }

    /// Nil while the remote views gate is closed.
    init?(server: RemoteServerRef, mode: Mode, data: any RemoteDataSubscribing, clock: any SchedulingClock,
          onEvent: @escaping @MainActor (Event) -> Void) {
        self.server = server
        self.mode = mode
        self.data = data
        self.clock = clock
        startConnection()
        current = open(mode)
        guard current != nil else { return nil }
        self.onEvent = onEvent
    }

    private var label: String { "terminal list of \(server.pin.prefix(8))" }

    // MARK: - For the registry

    func setMode(_ mode: Mode) {
        guard mode != self.mode else { return }
        self.mode = mode
        guard let current else { return }
        drop(&next)
        guard current.mode != mode else { return }
        guard let opening = open(mode) else { return end() }
        if isLive {
            next = opening
        } else {
            // Opened first, so that the connection stays.
            self.current = opening
            current.subscription?.cancel()
        }
    }

    /// The gateway tries a paused one no more. For a server that doesn't answer.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        current?.subscription?.setPaused(paused)
        next?.subscription?.setPaused(paused)
    }

    /// Tries again some time after the server ended the subscription.
    func retryIfDue() {
        guard let endedAt, onEvent != nil, clock.uptime - endedAt >= Self.retryAfter else { return }
        self.endedAt = nil
        startConnection()
        current = open(mode)
        if current == nil { self.endedAt = clock.uptime }
    }

    /// Whether the server ended it, and `retryIfDue` waits.
    var isEnded: Bool { endedAt != nil }

    /// Final. No event follows, and a `read` that waits gets nil.
    func cancel() {
        onEvent = nil
        isLive = false
        endedAt = nil
        startConnection()
        decoding?.cancel()
        dropAll()
    }

    /// A list that the server read after this call, for example after a Forget.
    /// Lists that come meanwhile wait, and an older one is dropped. Nil without
    /// an answer: then the subscription starts over, and the caller asks the
    /// server itself.
    func read() async -> List? {
        guard isLive else { return nil }
        if let queuedRead { return await queuedRead.value }
        let previous = sentRead
        let read = Task { [weak self] () -> List? in
            _ = await previous?.value
            return await self?.sendRead()
        }
        queuedRead = read
        return await read.value
    }

    private func sendRead() async -> List? {
        sentRead = queuedRead
        queuedRead = nil
        defer {
            sentRead = nil
            drop(&retired)
            decodeNext()
        }
        guard isLive, let opening = current else { return nil }
        let asked = generation
        let snapshot = await RemoteServerDirectory.answer(within: Self.readLimit, clock: clock) { () -> TerminalsSnapshot? in
            guard let json = await opening.request(TerminalsService.read) else { return nil }
            return await Self.decode(json)
        }
        // On a new connection its first list is the newer one.
        guard asked == generation else { return nil }
        guard let snapshot else {
            logger.notice("\(self.label, privacy: .public): no answer to a read, starting over")
            startOver()
            return nil
        }
        return accept(snapshot)
    }

    // MARK: - The subscription

    private func open(_ mode: Mode) -> Opening? {
        let opening = Opening(mode: mode)
        opening.subscription = data.subscribe(server: server, open: mode.dataOpen, paused: isPaused) { [weak self, weak opening] event in
            guard let self, let opening else { return }
            receive(event, from: opening)
        }
        return opening.subscription == nil ? nil : opening
    }

    private func drop(_ opening: inout Opening?) {
        opening?.subscription?.cancel()
        opening = nil
    }

    private func dropAll() {
        drop(&next)
        drop(&current)
        drop(&retired)
    }

    private func receive(_ event: RemoteDataEvent, from opening: Opening) {
        guard opening === current || opening === next else { return }
        switch event {
        case .opened:
            // On the connection that is live already, whose revisions go on.
            if opening === next, isLive { return }
            // A change of permissions reconnects without saying that the last one is gone.
            lose("reconnected")
            startConnection()
        case .snapshot(_, let json):
            if opening === next {
                if sentRead != nil, retired == nil { retired = current } else { current?.subscription?.cancel() }
                current = opening
                next = nil
            }
            pending = json
            decodeNext()
        case .events:
            break
        case .interrupted(let error, _, _), .notPermitted(let error), .needsUser(let error):
            if opening === next {
                // The server can refuse this one alone, for now.
                if isLive { return }
            } else if next != nil {
                drop(&current)
                current = next
                next = nil
            }
            lose(error.kind.rawValue)
        case .ended(let error):
            logger.notice("\(self.label, privacy: .public): ended, \(error.kind.rawValue, privacy: .public)")
            end()
        }
    }

    private func startConnection() {
        Self.connections += 1
        connection = Self.connections
        revision = nil
        generation += 1
        pending = nil
    }

    private func lose(_ reason: String) {
        generation += 1
        pending = nil
        guard isLive else { return }
        isLive = false
        logger.notice("\(self.label, privacy: .public): lost, \(reason, privacy: .public)")
        onEvent?(.lost)
    }

    private func end() {
        dropAll()
        endedAt = clock.uptime
        lose("ended")
    }

    /// Closed before it is opened: the gateway would share the old one, and its last list.
    private func startOver() {
        dropAll()
        startConnection()
        current = open(mode)
        if current == nil { endedAt = clock.uptime }
        lose("started over")
    }

    // MARK: - Lists

    /// One at a time and off the main actor; of those that come meanwhile only the newest.
    private func decodeNext() {
        guard decoding == nil, !isReading, let json = pending, onEvent != nil else { return }
        pending = nil
        let (begun, count, last) = (generation, acceptedCount, accepted)
        decoding = Task { [weak self] in
            let decoded = await Self.decode(json, last: last)
            guard let self else { return }
            decoding = nil
            if begun == generation {
                if isReading || count != acceptedCount {
                    // It was compared with a list that isn't the last one any more, or waits for the read.
                    pending = pending ?? json
                } else if let decoded {
                    take(decoded.snapshot, onlyActivity: decoded.onlyActivity)
                } else {
                    logger.error("\(self.label, privacy: .public): a list of \(json.count, privacy: .public) bytes can't be read")
                    // The server has to be asked until one can.
                    if pending == nil { lose("unreadable") }
                }
            }
            decodeNext()
        }
    }

    private func take(_ snapshot: TerminalsSnapshot, onlyActivity: Bool) {
        guard let list = accept(snapshot) else {
            logger.info("\(self.label, privacy: .public): revision \(snapshot.revision, privacy: .public) is older, dropped")
            return
        }
        let isFirst = !isLive
        if isFirst {
            isLive = true
            logger.notice("\(self.label, privacy: .public): live, \(snapshot.terminals.count, privacy: .public) terminals, revision \(snapshot.revision, privacy: .public)")
            onEvent?(.live)
        }
        onEvent?(.list(list, onlyActivity: onlyActivity && !isFirst))
    }

    /// Nil for one that is older than the last one.
    private func accept(_ snapshot: TerminalsSnapshot) -> List? {
        if let revision, snapshot.revision <= revision { return nil }
        revision = snapshot.revision
        accepted = snapshot.terminals
        acceptedCount += 1
        return List(terminals: snapshot.terminals, asOf: snapshot.asOf, order: Order(connection: connection, revision: snapshot.revision))
    }

    private nonisolated static func decode(_ json: JSONValue) async -> TerminalsSnapshot? {
        try? json.decode(TerminalsSnapshot.self)
    }

    private nonisolated static func decode(_ json: Data, last: [TerminalInfo]?) async -> (snapshot: TerminalsSnapshot, onlyActivity: Bool)? {
        guard let snapshot = try? BelfryJSON.decoder().decode(TerminalsSnapshot.self, from: json) else { return nil }
        return (snapshot, last?.map(withoutActivity) == snapshot.terminals.map(withoutActivity))
    }

    private nonisolated static func withoutActivity(_ terminal: TerminalInfo) -> TerminalInfo {
        var terminal = terminal
        terminal.title = ""
        terminal.lastOutputAt = nil
        terminal.lastInputAt = nil
        // Another one with each command in a shell, and with each tool of an agent.
        terminal.foregroundPid = nil
        terminal.status = nil
        return terminal
    }
}
