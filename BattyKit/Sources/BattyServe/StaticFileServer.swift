// StaticFileServer.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "StaticFileServer")

public nonisolated enum StaticServerError: Error, Equatable, Sendable {
    case portInUse(Int)
    case bindFailed(String)
    case notADirectory(String)

    public var message: String {
        switch self {
        case .portInUse(let port): "port \(port) is in use"
        case .bindFailed(let reason): "could not listen on 127.0.0.1: \(reason)"
        case .notADirectory(let path): "not a directory: \(path)"
        }
    }
}

public nonisolated struct StaticServerStats: Equatable, Sendable {
    public var requestCount = 0
    public var reloadClientCount = 0

    public init(requestCount: Int = 0, reloadClientCount: Int = 0) {
        self.requestCount = requestCount
        self.reloadClientCount = reloadClientCount
    }
}

/// What the in-app backend needs from a server, so its tests can use a fake
/// that never binds.
public nonisolated protocol StaticServing: AnyObject, Sendable {
    func start(port: UInt16?) async throws(StaticServerError) -> UInt16
    func stop()
    /// Returns once the port `stop()` released can be bound again.
    func waitUntilStopped() async
    func broadcastReload()
    var stats: StaticServerStats { get }
    /// Extra `Host` values accepted besides loopback; safe from any thread.
    func setAllowedHosts(_ hosts: Set<String>)
}

/// A loopback-only HTTP/1.1 static file server. Binds `127.0.0.1` and
/// nothing else. Socket events run on `queue`; mutable state is behind
/// `state`'s lock so `stop()` can run synchronously from the main actor.
public nonisolated final class StaticFileServer: StaticServing, @unchecked Sendable {
    /// One accepted connection. `channel` closes the descriptor.
    private final class Client: @unchecked Sendable {
        let channel: DispatchIO
        /// Both only on the server's `queue`.
        var received = Data()
        var hasAnswer = false

        init(descriptor: Int32, queue: DispatchQueue) {
            channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in close(descriptor) }
            channel.setLimit(lowWater: 1)
            channel.setLimit(highWater: 64 * 1024)
        }
    }

    private struct State {
        /// From the call of `start` until the listener is stored or has failed.
        var isStarting = false
        /// Until its descriptor is closed, so also while stopping.
        var listener: DispatchSourceRead?
        var port: UInt16 = 0
        var isStopping = false
        var clients: [ObjectIdentifier: Client] = [:]
        var eventClients: [ObjectIdentifier: Client] = [:]
        var stopWaiters: [CheckedContinuation<Void, Never>] = []
        var allowedHosts: Set<String> = []
    }

    public let resolver: StaticFilePathResolver
    public let injectsReloadScript: Bool
    private let queue = DispatchQueue(label: "co.sstools.Batty.StaticFileServer")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let counters = OSAllocatedUnfairLock(initialState: StaticServerStats())
    private let isAnswering: @Sendable (UInt16) -> Bool

    public convenience init(resolver: StaticFilePathResolver, injectsReloadScript: Bool) {
        self.init(resolver: resolver, injectsReloadScript: injectsReloadScript) { LoopbackListener.isAnswering(on: $0) }
    }

    init(resolver: StaticFilePathResolver, injectsReloadScript: Bool, isAnswering: @escaping @Sendable (UInt16) -> Bool) {
        self.resolver = resolver
        self.injectsReloadScript = injectsReloadScript
        self.isAnswering = isAnswering
    }

    deinit { stop() }

    public var stats: StaticServerStats { counters.withLock { $0 } }

    public var port: UInt16 { state.withLockUnchecked { $0.port } }

    public func setAllowedHosts(_ hosts: Set<String>) {
        state.withLockUnchecked { $0.allowedHosts = hosts }
    }

    /// Fails when the server already listens, also while it is stopping, or
    /// when `stop()` is called before it listens.
    public func start(port requested: UInt16?) async throws(StaticServerError) -> UInt16 {
        let isFirst = state.withLockUnchecked { state -> Bool in
            guard !state.isStarting, state.listener == nil else { return false }
            state.isStarting = true
            state.isStopping = false
            return true
        }
        guard isFirst else { throw .bindFailed("already started") }
        let result: Result<UInt16, StaticServerError> = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.listen(on: requested)) }
        }
        let bound = try result.get()
        logger.info("serving \(self.resolver.rootRealPath, privacy: .private) on 127.0.0.1:\(bound)")
        return bound
    }

    private func listen(on requested: UInt16?) -> Result<UInt16, StaticServerError> {
        let descriptor: Int32
        let port: UInt16
        do throws(StaticServerError) {
            (descriptor, port) = try LoopbackListener.open(port: requested, isAnswering: isAnswering)
        } catch {
            listenerClosed()
            return .failure(error)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            self?.acceptAll(from: descriptor, source: source)
        }
        source.setCancelHandler { [weak self] in
            close(descriptor)
            self?.listenerClosed()
        }
        let isWanted = state.withLockUnchecked { state -> Bool in
            state.isStarting = false
            state.listener = source
            guard !state.isStopping else { return false }
            state.port = port
            return true
        }
        source.activate()
        guard isWanted else {
            source.cancel()
            return .failure(.bindFailed("stopped"))
        }
        return .success(port)
    }

    /// Cancels the listener, every connection and every reload client.
    public func stop() {
        let (listener, clients) = state.withLockUnchecked { state -> (DispatchSourceRead?, [Client]) in
            let all = Array(state.clients.values) + Array(state.eventClients.values)
            state.clients = [:]
            state.eventClients = [:]
            state.isStopping = true
            return (state.listener, all)
        }
        counters.withLock { $0.reloadClientCount = 0 }
        listener?.cancel()
        clients.forEach { $0.channel.close(flags: .stop) }
    }

    /// Returns once the listening socket is closed, so its port is free.
    public func waitUntilStopped() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let stopped = state.withLockUnchecked { state -> Bool in
                if state.listener == nil, !state.isStarting { return true }
                state.stopWaiters.append(continuation)
                return false
            }
            if stopped { continuation.resume() }
        }
    }

    public func broadcastReload() {
        let clients = state.withLockUnchecked { Array($0.eventClients.values) }
        let message = Data("data: reload\n\n".utf8)
        for client in clients { write(message, to: client) }
    }

    private func listenerClosed() {
        let waiters = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
            state.isStarting = false
            state.listener = nil
            defer { state.stopWaiters = [] }
            return state.stopWaiters
        }
        waiters.forEach { $0.resume() }
    }

    private func acceptAll(from descriptor: Int32, source: DispatchSourceRead) {
        while !source.isCancelled {
            switch LoopbackListener.acceptNext(descriptor) {
            case .connection(let accepted):
                serve(accepted)
            case .none:
                return
            case .failed(let code):
                logger.error("accept failed: \(String(cString: strerror(code)), privacy: .public); trying again in half a second")
                source.suspend()
                queue.asyncAfter(deadline: .now() + 0.5) { source.resume() }
                return
            }
        }
    }

    private func serve(_ descriptor: Int32) {
        let client = Client(descriptor: descriptor, queue: queue)
        let isServing = state.withLockUnchecked { state -> Bool in
            guard !state.isStopping else { return false }
            state.clients[ObjectIdentifier(client)] = client
            return true
        }
        guard isServing else {
            client.channel.close(flags: .stop)
            return
        }
        // Reads until the other side closes, which also notices a browser
        // tab with a reload connection going away.
        client.channel.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, _ in
            guard let self else {
                client.channel.close(flags: .stop)
                return
            }
            if let data, !data.isEmpty { self.receive(data, from: client) }
            if done { self.inputEnded(client) }
        }
    }

    private func receive(_ data: DispatchData, from client: Client) {
        guard !client.hasAnswer else { return }
        client.received.append(contentsOf: data)
        switch HTTPRequestHead.parse(client.received) {
        case .success(let head):
            respond(to: head, client)
        case .failure(.incomplete):
            break
        case .failure(.tooLarge):
            send(StaticHTTPResponder.simple(431), to: client)
        case .failure(.malformed):
            send(StaticHTTPResponder.simple(400), to: client)
        }
    }

    /// A client may close its side after the request and still read the
    /// answer, so only one with no answer under way is closed.
    private func inputEnded(_ client: Client) {
        let isEventClient = state.withLockUnchecked { $0.eventClients[ObjectIdentifier(client)] != nil }
        if isEventClient || !client.hasAnswer { drop(client) }
    }

    private func drop(_ client: Client) {
        let key = ObjectIdentifier(client)
        let count = state.withLockUnchecked { state -> Int in
            state.clients[key] = nil
            state.eventClients[key] = nil
            return state.eventClients.count
        }
        counters.withLock { $0.reloadClientCount = count }
        client.channel.close(flags: .stop)
    }

    private func respond(to head: HTTPRequestHead, _ client: Client) {
        counters.withLock { $0.requestCount += 1 }
        let (port, allowedHosts) = state.withLockUnchecked { ($0.port, $0.allowedHosts) }
        let options = StaticResponderOptions(port: port, injectsReloadScript: injectsReloadScript, allowedHosts: allowedHosts)
        let response = StaticHTTPResponder.respond(to: head, resolver: resolver, options: options)
        guard response.kind == .eventStream else {
            send(response, to: client)
            return
        }
        client.hasAnswer = true
        let key = ObjectIdentifier(client)
        let count = state.withLockUnchecked { state -> Int? in
            guard state.clients.removeValue(forKey: key) != nil else { return nil }
            state.eventClients[key] = client
            return state.eventClients.count
        }
        guard let count else { return }
        counters.withLock { $0.reloadClientCount = count }
        write(response.serializedHead + response.body, to: client)
    }

    private func send(_ response: StaticResponse, to client: Client) {
        client.hasAnswer = true
        write(response.serializedHead + response.body, to: client, thenClose: true)
    }

    private func write(_ data: Data, to client: Client, thenClose: Bool = false) {
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        client.channel.write(offset: 0, data: payload, queue: queue) { [weak self] done, _, error in
            guard done, thenClose || error != 0 else { return }
            self?.drop(client)
        }
    }
}
