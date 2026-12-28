// GatewayService.swift

import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayService")

/// The key's status as reported to the app, and the identity calls use.
public nonisolated struct GatewayLoadedKey: Sendable {
    public var status: GatewayKeyStatus
    public var identity: DeviceIdentity?

    public init(status: GatewayKeyStatus, identity: DeviceIdentity?) {
        self.status = status
        self.identity = identity
    }
}

/// The gateway's side of each app channel. All state lives on `queue`.
///
/// The key is loaded on the first `hello` and kept once it is ready; while it
/// has failed, each later `hello` or call tries again, so fixing the file
/// recovers without restarting the helper. The paired-server store is opened
/// on the first call and retried the same way while it can't be read.
///
/// Without a client it stays for `idleGrace`, holding no connection and no
/// token, and then reports that it is idle.
public nonisolated final class GatewayService: @unchecked Sendable {
    /// Longer than the 10 s in which launchd starts a job only once. A helper
    /// that exited sooner after its start would be missing for the rest of
    /// them, also when its only client was a request the app had given up.
    public static let idleGrace: Duration = .seconds(30)

    public let queue = DispatchQueue(label: "co.sstools.Batty.GatewayService")
    private let loadKey: @Sendable () -> GatewayLoadedKey
    private let openStore: @Sendable () -> Result<PairedServerStore, GatewayCallError>
    private let makeClient: BelfryClientFactory
    private let pairings: GatewayPairings
    private let now: @Sendable () -> Date
    private let maxResponseLength: Int
    private let writerHighWater: Int
    private let writerLowWater: Int
    private let onStreamPaused: (@Sendable (UInt64) -> Void)?
    private let dataClock: any GatewayClock
    private let capabilityAsks: GatewayCapabilityAsks
    let reachability: GatewayReachability
    let liveness: GatewayLiveness
    private let dataLinger: Duration
    private let dataBudget: Int
    private let maxEventBatches: Int
    private let onDataPulled: (@Sendable (UInt64) -> Void)?
    /// Made on the first data message.
    private var dataHubStorage: GatewayDataHub?
    private let idleClock: any GatewayClock
    private let idleGrace: Duration
    private let onIdle: @Sendable () -> Void
    /// Runs while there is no client; `idleToken` tells it from an earlier one.
    private var idleTimer: Task<Void, Never>?
    private(set) var idleToken = 0
    private let pid: Int32
    private let clientName: String
    /// Bonjour discovery, shared by every channel that asked for it.
    public let discovery: GatewayDiscovery
    /// The opened store, readable off `queue` for discovery's pin matching.
    private let openedStore: OpenedStore
    private var cachedKey: GatewayLoadedKey?
    private var store: PairedServerStore?
    private var clients: [UInt64: Client] = [:]
    private var nextClientID: UInt64 = 0
    /// Tokens for servers bound to an account, asked of the app.
    public let tokenBroker: GatewayTokenBroker
    /// Clients that said they provide tokens, in the order they greeted.
    private var tokenProviders: [UInt64] = []
    private struct TokenAsk {
        let clientID: UInt64
        let continuation: CheckedContinuation<GatewayTokenResponse.Result, any Error>
        let deadline: Task<Void, Never>
    }

    private var tokenAsks: [UInt64: TokenAsk] = [:]
    private var nextTokenAskID: UInt64 = 0
    /// Runs each token ask's deadline.
    private let tokenAskClock: any GatewayClock
    /// How long a token ask may go unanswered. The app answers from memory or one refresh, so
    /// an ask this old means it is stuck; failing it frees every request waiting on it.
    private let tokenAskBound: Duration

    /// Why a token ask got no answer.
    enum TokenAskError: Error {
        case noProvider
        case providerClosed
        case timedOut
    }

    private final class Client {
        // Keyed by this, not the fd: a reused fd must never get another client's responses.
        let id: UInt64
        let fd: Int32
        let source: DispatchSourceRead
        let writer: GatewaySocketWriter
        var decoder = GatewayFrameDecoder()
        var greeted = false
        var providesTokens = false
        var hearsSilence = false
        var calls: [UInt64: Task<Void, Never>] = [:]
        var streams: [UInt64: GatewayStreamRelay] = [:]
        let outbox: GatewayDataOutbox
        /// Stream pumps paused until the writer drains; resumed with false
        /// when the client goes away.
        var roomWaiters: [(Bool) -> Void] = []

        init(id: UInt64, fd: Int32, source: DispatchSourceRead, writer: GatewaySocketWriter, outbox: GatewayDataOutbox) {
            self.id = id
            self.fd = fd
            self.source = source
            self.writer = writer
            self.outbox = outbox
        }
    }

    /// `maxResponseLength` bounds a response frame; tests lower it, and the
    /// writer marks. `onStreamPaused` reports a stream waiting for the app to
    /// read, for tests. `dataClock` runs data backoff and linger, and
    /// how long a server's address gets to answer; `livenessClock` how long an open
    /// connection's server does;
    /// `dataBudget` and `maxEventBatches` size each client's data outbox;
    /// `onDataPulled` reports a payload put in an outbox, with its
    /// subscription id, for tests. `clientName` is what the app calls itself on its servers.
    /// `onIdle` is called once no client was there for `idleGrace` on `idleClock`.
    public init(
        pid: Int32 = getpid(),
        clientName: String = ServiceNames.current.cliCommandName,
        loadKey: @escaping @Sendable () -> GatewayLoadedKey,
        openStore: @escaping @Sendable () -> Result<PairedServerStore, GatewayCallError>,
        makeClient: @escaping BelfryClientFactory = BelfryClients.live,
        startPairing: @escaping BelfryPINPairingStarter = BelfryClients.livePINPairing,
        now: @escaping @Sendable () -> Date = Date.init,
        maxResponseLength: Int = Int(GatewayFrame.maxFrameLength),
        writerHighWater: Int = 4 * 1024 * 1024,
        writerLowWater: Int = 1024 * 1024,
        onStreamPaused: (@Sendable (UInt64) -> Void)? = nil,
        dataClock: any GatewayClock = ContinuousGatewayClock(),
        livenessClock: any GatewayClock = ContinuousGatewayClock(),
        dataLinger: Duration = .seconds(30),
        dataBudget: Int = 256 * 1024,
        maxEventBatches: Int = 64,
        onDataPulled: (@Sendable (UInt64) -> Void)? = nil,
        tokenAskClock: any GatewayClock = ContinuousGatewayClock(),
        tokenAskBound: Duration = .seconds(30),
        browse: @escaping GatewayDiscovery.Browse = { BelfryBrowser.browse() },
        idleClock: any GatewayClock = ContinuousGatewayClock(),
        idleGrace: Duration = GatewayService.idleGrace,
        onIdle: @escaping @Sendable () -> Void
    ) {
        let openedStore = OpenedStore()
        self.openedStore = openedStore
        let discovery = GatewayDiscovery(browse: browse, pairedPins: { openedStore.value?.servers().map(\.pin) ?? [] })
        self.discovery = discovery
        self.onStreamPaused = onStreamPaused
        self.dataClock = dataClock
        capabilityAsks = GatewayCapabilityAsks(clock: dataClock)
        reachability = GatewayReachability(clock: dataClock)
        liveness = GatewayLiveness(clock: livenessClock)
        self.tokenAskClock = tokenAskClock
        self.tokenAskBound = tokenAskBound
        self.dataLinger = dataLinger
        self.dataBudget = dataBudget
        self.maxEventBatches = maxEventBatches
        self.onDataPulled = onDataPulled
        self.writerHighWater = writerHighWater
        self.writerLowWater = writerLowWater
        self.pid = pid
        self.clientName = clientName
        self.loadKey = loadKey
        self.openStore = openStore
        self.makeClient = makeClient
        let broker = GatewayTokenBroker(now: now)
        tokenBroker = broker
        pairings = GatewayPairings(startPairing: startPairing, now: now,
                                   otherAddresses: { discovery.pairingAddresses(pin: $0, pairedAt: $1) })
        self.now = now
        self.maxResponseLength = maxResponseLength
        self.idleClock = idleClock
        self.idleGrace = idleGrace
        self.onIdle = onIdle
        broker.setAsk { [weak self] account, serverName, need in
            guard let self else { throw TokenAskError.noProvider }
            return try await self.askForToken(account: account, serverName: serverName, need: need)
        }
    }

    deinit { idleTimer?.cancel() }

    /// Starts the grace time before there is a client. The request that started
    /// the helper may be gone before it arrives here.
    public func startIdleTimer() {
        queue.async { [self] in
            guard clients.isEmpty, idleTimer == nil else { return }
            armIdleTimer()
        }
    }

    /// On `queue`; for tests.
    var isWaitingToExit: Bool { idleTimer != nil }

    private func becomeIdle() {
        logger.notice("last client closed; staying for \(self.idleGrace.components.seconds, privacy: .public) s")
        dataHubStorage?.closeIdleLinks()
        tokenBroker.evictAll()
        // The network may change while no app reports it.
        reachability.forgetAll()
        armIdleTimer()
    }

    private func armIdleTimer() {
        idleTimer?.cancel()
        idleToken += 1
        let token = idleToken
        idleTimer = Task { [weak self, idleClock, idleGrace] in
            await idleClock.sleep(for: idleGrace)
            guard !Task.isCancelled, let self else { return }
            queue.async { self.idleTimerEnded(token) }
        }
    }

    /// On `queue`. The wait can end just before a client is added, and get here after it.
    func idleTimerEnded(_ token: Int) {
        guard token == idleToken, clients.isEmpty else { return }
        idleTimer = nil
        onIdle()
    }

    private func stopIdleTimer() {
        guard let idleTimer else { return }
        idleTimer.cancel()
        self.idleTimer = nil
        idleToken += 1
        if nextClientID > 0 { logger.notice("a client came back") }
    }

    /// Sends a `tokenRequest` to the providing client that greeted last and waits for its
    /// answer. Throws when there is none, when it closes first, or after `tokenAskBound`.
    private func askForToken(account: AccountRequirements, serverName: String?, need: GatewayTokenNeed) async throws -> GatewayTokenResponse.Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let clientID = tokenProviders.last(where: { clients[$0] != nil }), let client = clients[clientID] else {
                    continuation.resume(throwing: TokenAskError.noProvider)
                    return
                }
                nextTokenAskID += 1
                let id = nextTokenAskID
                let deadline = Task { [weak self, tokenAskClock, tokenAskBound] in
                    await tokenAskClock.sleep(for: tokenAskBound)
                    guard !Task.isCancelled, let self else { return }
                    queue.async { self.expireTokenAsk(id) }
                }
                tokenAsks[id] = TokenAsk(clientID: clientID, continuation: continuation, deadline: deadline)
                send(.tokenRequest(GatewayTokenRequest(id: id, account: account, serverName: serverName, need: need)), to: client)
            }
        }
    }

    /// On `queue`. A late `tokenResponse` to it is then ignored as unknown.
    private func expireTokenAsk(_ id: UInt64) {
        guard let ask = tokenAsks.removeValue(forKey: id) else { return }
        logger.notice("token ask \(id, privacy: .public) went unanswered for \(self.tokenAskBound, privacy: .public)")
        ask.continuation.resume(throwing: TokenAskError.timedOut)
    }

    /// Takes ownership of `fd`.
    public func addClient(fd: Int32) {
        queue.async { [self] in
            SIGPIPESuppression.apply(to: fd)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            stopIdleTimer()
            nextClientID += 1
            let id = nextClientID
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            // Both the read source and the writer must finish cancelling first.
            let closer = DescriptorCloser(fd: fd, holders: 2)
            let writer = GatewaySocketWriter(fd: fd, queue: queue, highWater: writerHighWater, lowWater: writerLowWater, onCancelled: { closer.release() }) { [weak self] in
                guard let self, let client = clients[id] else { return }
                logger.error("closing a client: it isn't reading")
                remove(client)
            }
            let outbox = GatewayDataOutbox(sink: writer, budget: dataBudget, maxEventBatches: maxEventBatches)
            let client = Client(id: id, fd: fd, source: source, writer: writer, outbox: outbox)
            writer.onBelowLowWater = { [weak client] in
                guard let client else { return }
                let waiters = client.roomWaiters
                client.roomWaiters.removeAll()
                waiters.forEach { $0(true) }
            }
            source.setEventHandler { [weak self] in self?.readAvailable(id: id) }
            source.setCancelHandler { closer.release() }
            clients[id] = client
            source.resume()
        }
    }

    private func readAvailable(id: UInt64) {
        guard let client = clients[id] else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(client.fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            remove(client)
            return
        }
        let frames: [GatewayFrame]
        do {
            frames = try client.decoder.append(Data(buffer[0..<count]))
        } catch {
            reject(client, .malformed, "bad frame: \(error)")
            return
        }
        for frame in frames {
            guard clients[id] != nil else { return }
            guard let message = try? GatewayMessage(frame: frame) else {
                reject(client, .malformed, "malformed \(frame.type)")
                return
            }
            handle(message, from: client)
        }
    }

    private func handle(_ message: GatewayMessage, from client: Client) {
        switch message {
        case .hello(let hello):
            guard hello.protocolVersion == GatewayProtocolVersion.current else {
                reject(client, .protocolMismatch, "gateway speaks \(GatewayProtocolVersion.current), app sent \(hello.protocolVersion)")
                return
            }
            client.greeted = true
            client.hearsSilence = hello.hearsSilence
            if hello.providesTokens, !client.providesTokens {
                client.providesTokens = true
                tokenProviders.append(client.id)
            }
            let key = currentKey().status
            logger.info("hello from \(hello.clientKind, privacy: .public); key ready=\(key.isReady, privacy: .public), provides tokens=\(hello.providesTokens, privacy: .public)")
            send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: GatewayProtocolVersion.gatewayVersion, pid: pid, key: key, readsRawOutput: true, passesCreateIDs: true, takesRunCalls: true, passesStartIDs: true, passesInputNotTyped: true, passesRestartGuards: true, confirmsSends: true)), to: client)
        case .request(let request) where client.greeted:
            switch request.call {
            case .networkChanged(let online):
                reachability.forgetAll()
                dataHub().networkChanged(online: online)
                liveness.networkChanged(online: online)
                respond(request.id, .success(.done), to: client)
            case .discoveryStart:
                // Opened now so the first matches can name paired servers.
                _ = currentStore()
                let clientID = client.id
                discovery.addInterest(clientID: clientID) { [weak self] event in
                    guard let self else { return }
                    queue.async {
                        guard let client = self.clients[clientID] else { return }
                        self.send(.discovery(event), to: client)
                    }
                }
                respond(request.id, .success(.done), to: client)
            case .discoveryStop:
                discovery.removeInterest(clientID: client.id)
                respond(request.id, .success(.done), to: client)
            case .signOut(let issuer, let audience):
                tokenBroker.evict(GatewayAccountKey(issuer: issuer, audience: audience))
                respond(request.id, .success(.done), to: client)
            case .streamFlush(let streamID):
                guard let stream = client.streams[streamID] else {
                    return respond(request.id, .failure(.other("no such stream")), to: client)
                }
                let clientID = client.id
                client.calls[request.id]?.cancel()
                client.calls[request.id] = Task { [weak self] in
                    let result: GatewayResult = await stream.flushed() ? .success(.done) : .failure(.other("the stream ended first"))
                    guard let self else { return }
                    queue.async { self.finish(clientID: clientID, requestID: request.id, result: result) }
                }
            case .tailnetCandidates(let json, let port):
                let servers = (try? currentStore().get())?.servers() ?? []
                discovery.learnTailnet(statusJSON: json, servers: servers)
                respond(request.id, .success(.tailnet(GatewayDiscovery.tailnetCandidates(statusJSON: json, port: port, servers: servers))), to: client)
            default:
                start(request, for: client)
            }
        case .streamOpen(let open) where client.greeted:
            openStream(open, for: client)
        case .streamData(let streamID, let frame) where client.greeted:
            if let relay = client.streams[streamID] {
                relay.send(frame)
            } else {
                logger.debug("data for unknown stream \(streamID, privacy: .public) ignored")
            }
        case .streamClose(let close) where client.greeted:
            client.streams.removeValue(forKey: close.streamID)?.close()
        case .dataOpen(let open) where client.greeted:
            switch makeRelay() {
            case .failure(let error):
                client.outbox.end(GatewayDataEnded(subscriptionID: open.subscriptionID, reason: .failed(error)))
            case .success(let relay):
                dataHub().open(open, clientID: client.id, relay: relay, outbox: client.outbox)
            }
        case .dataPause(let control) where client.greeted:
            dataHubStorage?.pause(clientID: client.id, subscriptionID: control.subscriptionID)
        case .dataResume(let control) where client.greeted:
            dataHubStorage?.resume(clientID: client.id, subscriptionID: control.subscriptionID)
        case .dataClose(let control) where client.greeted:
            dataHubStorage?.close(clientID: client.id, subscriptionID: control.subscriptionID)
        case .tokenResponse(let response) where client.greeted:
            guard let ask = tokenAsks[response.id], ask.clientID == client.id else {
                logger.notice("token response to an unknown ask ignored")
                return
            }
            tokenAsks[response.id] = nil
            ask.deadline.cancel()
            ask.continuation.resume(returning: response.result)
        default:
            if !client.greeted { reject(client, .helloRequired, "the first frame must be hello") }
        }
    }

    private func dataHub() -> GatewayDataHub {
        if let dataHubStorage { return dataHubStorage }
        let hub = GatewayDataHub(queue: queue, clock: dataClock, liveness: liveness, linger: dataLinger, onDataPulled: onDataPulled)
        dataHubStorage = hub
        return hub
    }

    private func makeRelay() -> Result<GatewayRelay, GatewayCallError> {
        let key = currentKey()
        guard let identity = key.identity else {
            let reason = switch key.status {
            case .failed(let reason): reason
            case .ready: "the key's identity couldn't be built"
            }
            return .failure(.keyUnavailable(reason: reason))
        }
        let discovery = discovery
        return currentStore().map {
            GatewayRelay(identity: identity, store: $0, makeClient: makeClient, reachability: reachability, now: now,
                         liveAddresses: { discovery.liveAddresses(pin: $0) }, broker: tokenBroker)
        }
    }

    private func openStream(_ open: GatewayStreamOpen, for client: Client) {
        let streamID = open.streamID
        client.streams.removeValue(forKey: streamID)?.close()
        let relay: GatewayRelay
        switch makeRelay() {
        case .failure(let error):
            send(.streamEnded(GatewayStreamEnded(streamID: streamID, reason: .failed(error))), to: client)
            return
        case .success(let made):
            relay = made
        }
        let clientID = client.id
        let stream = GatewayStreamRelay(
            open: open,
            clientName: clientName,
            relay: relay,
            deliver: { [weak self] data in await self?.deliver(data, streamID: streamID, clientID: clientID) ?? false },
            capabilityAsks: capabilityAsks,
            liveness: liveness,
            onSilence: { [weak self] silent in
                guard let self else { return }
                queue.async { self.streamSilence(GatewayStreamSilence(streamID: streamID, silent: silent), clientID: clientID) }
            },
            onEnd: { [weak self] ended in
                guard let self else { return }
                queue.async { self.streamEnded(ended, clientID: clientID) }
            }
        )
        client.streams[streamID] = stream
        stream.start()
    }

    /// Writes one stream frame and returns once the client's writer is below
    /// its high-water mark; false when the client is gone.
    private func deliver(_ frame: Data, streamID: UInt64, clientID: UInt64) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in
                guard let client = clients[clientID], client.streams[streamID] != nil else {
                    continuation.resume(returning: false)
                    return
                }
                send(.streamData(streamID: streamID, frame: frame), to: client)
                guard clients[clientID] != nil else {
                    continuation.resume(returning: false)
                    return
                }
                if client.writer.isAboveHighWater {
                    client.roomWaiters.append { continuation.resume(returning: $0) }
                    onStreamPaused?(streamID)
                } else {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private func streamSilence(_ silence: GatewayStreamSilence, clientID: UInt64) {
        guard let client = clients[clientID], client.hearsSilence, client.streams[silence.streamID] != nil else { return }
        send(.streamSilence(silence), to: client)
    }

    private func streamEnded(_ ended: GatewayStreamEnded, clientID: UInt64) {
        guard let client = clients[clientID], client.streams.removeValue(forKey: ended.streamID) != nil else { return }
        send(.streamEnded(ended), to: client)
    }

    private func start(_ request: GatewayRequest, for client: Client) {
        let relay: GatewayRelay
        switch makeRelay() {
        case .failure(let error):
            respond(request.id, .failure(error), to: client)
            return
        case .success(let made):
            relay = made
        }
        let identity = relay.identity
        let store = relay.store
        let pairings = pairings
        let clientID = client.id
        let requestID = request.id
        let call = request.call
        let hub: GatewayDataHub? = if case .dataRequest = call { dataHub() } else { nil }
        client.calls[requestID]?.cancel()
        client.calls[requestID] = Task { [weak self] in
            // A pairing spans several calls, so GatewayPairings holds it; the relay keeps no state.
            let result = switch call {
            case .pairStart(let start):
                await pairings.start(start, clientID: clientID, identity: identity, store: store)
            case .pairSubmitPIN(let handle, let pin, let shortName):
                await Self.submitAndRefresh(
                    await pairings.submitPIN(handle: handle, pin: pin, shortName: shortName, clientID: clientID, store: store),
                    relay: relay, store: store
                )
            case .pairCancel(let handle):
                await pairings.cancel(handle: handle, clientID: clientID)
            case .dataRequest(let subscriptionID, let request):
                await hub?.request(clientID: clientID, subscriptionID: subscriptionID, request) ?? .failure(.dataSubscriptionNotLive)
            default:
                await relay.perform(call)
            }
            guard let self else { return }
            queue.async {
                if case .remove(let pin) = call, case .success = result { self.endStreams(pin: pin) }
                self.finish(clientID: clientID, requestID: requestID, result: result)
            }
        }
    }

    /// A new pairing's reply carries the server's details: the gateway asks the
    /// server for its `ServerInfo` first. Its failure leaves the details nil.
    private static func submitAndRefresh(_ result: GatewayResult, relay: GatewayRelay, store: PairedServerStore) async -> GatewayResult {
        guard case .success(.paired(let server)) = result else { return result }
        await relay.refreshInfo(pinHex: server.pin)
        return .success(.paired(store.server(pinHex: server.pin) ?? server))
    }

    private func finish(clientID: UInt64, requestID: UInt64, result: GatewayResult) {
        guard let client = clients[clientID], client.calls.removeValue(forKey: requestID) != nil else { return }
        respond(requestID, result, to: client)
    }

    /// The server was unpaired, so every client's streams to it end as not paired.
    private func endStreams(pin: String) {
        for client in clients.values {
            client.streams.values.filter { $0.pin.lowercased() == pin.lowercased() }.forEach { $0.endNotPaired() }
        }
        dataHubStorage?.endServer(pin: pin)
    }

    private func respond(_ id: UInt64, _ result: GatewayResult, to client: Client) {
        var frame: GatewayFrame
        do {
            frame = try GatewayMessage.response(GatewayResponse(id: id, result: result)).frame()
        } catch {
            logger.error("couldn't encode a response: \(String(describing: error), privacy: .public)")
            guard let fallback = try? GatewayMessage.response(GatewayResponse(id: id, result: .failure(.other("the gateway couldn't encode the response")))).frame() else { return }
            frame = fallback
        }
        let length = 1 + frame.payload.count
        if length > maxResponseLength {
            logger.error("response of \(length, privacy: .public) bytes is over the limit")
            guard let tooLarge = try? GatewayMessage.response(GatewayResponse(id: id, result: .failure(.responseTooLarge(bytes: length)))).frame() else { return }
            frame = tooLarge
        }
        client.writer.enqueue(frame.encoded())
    }

    private func currentKey() -> GatewayLoadedKey {
        if let cachedKey, cachedKey.status.isReady { return cachedKey }
        let key = loadKey()
        cachedKey = key
        return key
    }

    private func currentStore() -> Result<PairedServerStore, GatewayCallError> {
        if let store { return .success(store) }
        let result = openStore()
        if case .success(let opened) = result {
            store = opened
            openedStore.value = opened
        }
        return result
    }

    private func reject(_ client: Client, _ code: GatewayErrorReply.Code, _ message: String) {
        logger.error("closing a client: \(code.rawValue, privacy: .public) \(message, privacy: .public)")
        send(.error(GatewayErrorReply(code: code, message: message)), to: client)
        remove(client)
    }

    private func send(_ message: GatewayMessage, to client: Client) {
        client.writer.enqueue(message.encoded())
    }

    private func remove(_ client: Client) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        tokenProviders.removeAll { $0 == client.id }
        let asks = tokenAsks.filter { $0.value.clientID == client.id }
        for id in asks.keys { tokenAsks[id] = nil }
        asks.values.forEach {
            $0.deadline.cancel()
            $0.continuation.resume(throwing: TokenAskError.providerClosed)
        }
        pairings.cancelAll(clientID: client.id)
        discovery.removeInterest(clientID: client.id)
        client.streams.values.forEach { $0.close() }
        client.streams.removeAll()
        dataHubStorage?.removeClient(client.id)
        client.outbox.cancel()
        let waiters = client.roomWaiters
        client.roomWaiters.removeAll()
        waiters.forEach { $0(false) }
        client.calls.values.forEach { $0.cancel() }
        client.calls.removeAll()
        client.writer.cancel()
        client.source.cancel()
        if clients.isEmpty { becomeIdle() }
    }
}

nonisolated private final class OpenedStore: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: PairedServerStore?
    var value: PairedServerStore? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
