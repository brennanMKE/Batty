// GatewayClient.swift

import BattyXPCCore
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayClient")

/// How the client gets its socket to BattyGateway. XPC in production; a
/// socket pair in tests, with the test playing the gateway.
nonisolated protocol GatewayChannelOpening: Sendable {
    func open(completion: @escaping @Sendable (_ fd: Int32?, _ reason: String?) -> Void)
}

/// Looks up BattyGateway's Mach service (launchd starts it on demand), checks
/// its code signature and asks it for a socket.
nonisolated struct XPCGatewayChannelOpener: GatewayChannelOpening {
    let machServiceName: String

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        nonisolated(unsafe) let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.remoteObjectInterface = XPCInterfaces.gatewayBootstrap
        OutgoingCodeSigningEnforcement.apply(to: connection, context: "GatewayClient")
        let once = HostOnce()
        connection.invalidationHandler = { @Sendable in
            if once.claim() { completion(nil, "The Remote Terminals helper isn't available.") }
        }
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            if once.claim() { completion(nil, error.localizedDescription) }
            connection.invalidate()
        } as? BattyGatewayBootstrap
        guard let proxy else {
            if once.claim() { completion(nil, "The Remote Terminals helper has the wrong interface.") }
            connection.invalidate()
            return
        }
        proxy.openChannel(clientKind: "app") { handle, reason in
            // The handle owns its descriptor; keep a duplicate.
            let fd = handle.map { dup($0.fileDescriptor) }
            if once.claim() {
                completion(fd.flatMap { $0 >= 0 ? $0 : nil }, reason)
            } else if let fd, fd >= 0 {
                Darwin.close(fd)
            }
            connection.invalidate()
        }
    }
}

/// What an open stream reports, on the client's queue, in order.
nonisolated enum GatewayStreamEvent: Sendable, Equatable {
    case frame(StreamFrame)
    /// Never delivered after the app's own `close()`.
    case ended(GatewayStreamEnded.Reason, terminal: TerminalInfo?)
}

/// One open terminal stream on the gateway channel.
nonisolated final class GatewayStreamHandle: Sendable {
    let streamID: UInt64
    private let client: GatewayClient

    init(streamID: UInt64, client: GatewayClient) {
        self.streamID = streamID
        self.client = client
    }

    func send(_ frame: StreamFrame) {
        client.sendStreamFrame(frame, streamID: streamID)
    }

    /// Detaches; no `ended` event follows.
    func close() {
        client.closeStream(streamID)
    }
}

/// What a data subscription reports, on the client's queue, in order.
nonisolated enum GatewayDataEvent: Sendable, Equatable {
    /// The server opened the subscription; again after every re-open.
    case opened(DataOpened, epoch: String)
    case payload(GatewayDataPayload)
    /// The connection dropped; the subscription is still alive.
    case interrupted(GatewayDataInterrupted)
    /// Never delivered after the app's own `close()`.
    case ended(GatewayDataEnded.Reason)
}

/// One data subscription on the gateway channel. Pause, resume and close
/// after close do nothing.
nonisolated final class GatewayDataHandle: Sendable {
    let subscriptionID: UInt64
    private let client: GatewayClient

    init(subscriptionID: UInt64, client: GatewayClient) {
        self.subscriptionID = subscriptionID
        self.client = client
    }

    func pause() {
        client.setDataPaused(true, subscriptionID: subscriptionID)
    }

    func resume() {
        client.setDataPaused(false, subscriptionID: subscriptionID)
    }

    /// Ends the subscription; no `ended` event follows.
    func close() {
        client.closeData(subscriptionID)
    }

    func request(_ request: DataRequest) async throws(GatewayCallError) -> JSONValue {
        guard case .dataResponse(let value) = try await client.call(.dataRequest(subscriptionID: subscriptionID, request)) else {
            throw .other("The data request got an unexpected reply.")
        }
        return value
    }
}

/// The app's connection to BattyGateway (#0827): hello/status, calls and
/// terminal streams and data subscriptions. All state lives on `queue`. A lost connection is not
/// retried; `start()` or `awaitConnected()` reconnects.
nonisolated final class GatewayClient: @unchecked Sendable {
    enum Status: Sendable, Equatable {
        case disabled
        case connecting
        case connected(GatewayHelloAck)
        case versionMismatch(gateway: Int?, app: Int)
        case unavailable(String)
    }

    static let shared = GatewayClient(opener: channelOpener())

    /// XPC to BattyGateway, unless a UI-test launch asks for the in-process
    /// stand-in with both `BATTY_UI_TEST_FAKE_GATEWAY` (a known scenario) and
    /// `BATTY_UI_TEST_MODE=1`.
    static func channelOpener(environment: [String: String] = ProcessInfo.processInfo.environment,
                              bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> any GatewayChannelOpening {
        if let scenario = UITestGateway.scenario(in: environment) {
            logger.notice("UI-test stand-in gateway: \(scenario.rawValue, privacy: .public)")
            return UITestGatewayChannelOpener(scenario: scenario)
        }
        let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) ?? .prod
        return XPCGatewayChannelOpener(machServiceName: ServiceNames.gatewayMachService(for: variant))
    }

    let queue = DispatchQueue(label: "co.sstools.Batty.GatewayClient")
    private let opener: any GatewayChannelOpening
    private let clock: any SchedulingClock
    private let helloTimeout: Duration
    private let protocolVersion: Int
    private var status: Status = .disabled
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var decoder = GatewayFrameDecoder()
    private var generation = 0
    private var timeoutTask: Task<Void, Never>?
    private var statusObservers: [@Sendable (Status) -> Void] = []
    private var discoveryObservers: [@Sendable (GatewayDiscoveryEvent) -> Void] = []
    private var pending: [UInt64: CheckedContinuation<GatewayResult, Never>] = [:]
    private var writer: GatewaySocketWriter?
    private var streams: [UInt64: @Sendable (GatewayStreamEvent) -> Void] = [:]
    private var dataSubscriptions: [UInt64: DataSubscription] = [:]
    /// Opens made while connecting, sent in order once connected.
    private var pendingDataOpens: [UInt64] = []
    private var connectWaiters: [(Status) -> Void] = []
    /// Answers the gateway's token requests for bound servers; set once by the app. Never
    /// presents UI. Unset, every request is answered `signInRequired`.
    private var tokenAnswerer: (@Sendable (GatewayTokenRequest) async -> GatewayTokenResponse.Result)?
    private let callIDs = CallIDs()
    private let streamIDs = CallIDs()
    private let dataIDs = CallIDs()

    private struct DataSubscription {
        var events: @Sendable (GatewayDataEvent) -> Void
        var target: GatewayServerTarget
        var open: DataOpen
        var paused: Bool
    }

    /// Shared by a call's queue block and its cancellation handler, so a
    /// cancel that arrives first is seen, and nothing outlives the call.
    private final class CallState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelledFlag = false
        var isCancelled: Bool { lock.withLock { cancelledFlag } }
        func cancel() { lock.withLock { cancelledFlag = true } }
    }

    private final class CallIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var last: UInt64 = 0
        func next() -> UInt64 { lock.withLock { last += 1; return last } }
    }

    init(opener: any GatewayChannelOpening, clock: any SchedulingClock = SystemClock(), helloTimeout: Duration = .seconds(5), protocolVersion: Int = GatewayProtocolVersion.current) {
        self.opener = opener
        self.clock = clock
        self.helloTimeout = helloTimeout
        self.protocolVersion = protocolVersion
    }

    /// Called on the client's queue with the current status and every change.
    func observeStatus(_ observer: @escaping @Sendable (Status) -> Void) {
        queue.async { [self] in
            statusObservers.append(observer)
            observer(status)
        }
    }

    /// Called on the client's queue with each discovery event the gateway pushes.
    func observeDiscovery(_ observer: @escaping @Sendable (GatewayDiscoveryEvent) -> Void) {
        queue.async { [self] in discoveryObservers.append(observer) }
    }

    /// Sets who answers the gateway's `tokenRequest`s.
    func answerTokenRequests(_ answer: @escaping @Sendable (GatewayTokenRequest) async -> GatewayTokenResponse.Result) {
        queue.async { [self] in tokenAnswerer = answer }
    }

    /// Connects unless already connecting or connected.
    func start() {
        queue.async { [self] in beginConnecting() }
    }

    /// Connects if needed and returns once connected or refused.
    func awaitConnected() async -> Status {
        await withCheckedContinuation { (continuation: CheckedContinuation<Status, Never>) in
            queue.async { [self] in
                switch status {
                case .connected, .versionMismatch:
                    continuation.resume(returning: status)
                default:
                    connectWaiters.append { continuation.resume(returning: $0) }
                    beginConnecting()
                }
            }
        }
    }

    private func beginConnecting() {
        switch status {
        case .connecting, .connected: return
        default: break
        }
        setStatus(.connecting)
        generation += 1
        let current = generation
        logger.notice("connecting to the Remote Terminals helper")
        opener.open { [weak self] fd, reason in
            guard let self else {
                if let fd { Darwin.close(fd) }
                return
            }
            queue.async {
                guard current == self.generation, case .connecting = self.status else {
                    if let fd { Darwin.close(fd) }
                    return
                }
                guard let fd else {
                    self.fail(.unavailable(reason ?? "The Remote Terminals helper isn't available."))
                    return
                }
                self.adopt(fd: fd)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            generation += 1
            closeSocket()
            setStatus(.disabled)
        }
    }

    /// Sends `call` to the gateway and waits for its answer. Fails at once
    /// unless connected; fails when the connection closes or the caller's task
    /// is cancelled, so no caller is left waiting.
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let id = callIDs.next()
        let state = CallState()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<GatewayResult, Never>) in
                queue.async { [self] in
                    if state.isCancelled {
                        continuation.resume(returning: .failure(.gatewayUnavailable(reason: "cancelled")))
                        return
                    }
                    guard case .connected = status, fd >= 0 else {
                        continuation.resume(returning: .failure(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")))
                        return
                    }
                    let data: Data
                    do {
                        data = try GatewayMessage.request(GatewayRequest(id: id, call: call)).frame().encoded()
                    } catch {
                        continuation.resume(returning: .failure(.other("The request couldn't be encoded: \(error)")))
                        return
                    }
                    pending[id] = continuation
                    logger.info("call \(id, privacy: .public): \(call.kind, privacy: .public)")
                    writer?.enqueue(data)
                }
            }
        } onCancel: {
            state.cancel()
            queue.async { [self] in
                pending.removeValue(forKey: id)?.resume(returning: .failure(.gatewayUnavailable(reason: "cancelled")))
            }
        }
        switch result {
        case .success(let reply): return reply
        case .failure(let error): throw error
        }
    }

    /// Calls waiting for an answer; for tests.
    func pendingCallCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: pending.count) }
        }
    }

    /// Opens a terminal stream. `events` runs on `queue`, in order; while not
    /// connected it gets `.ended(.failed(.gatewayUnavailable))` at once.
    func openStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool = false, since: UInt64? = nil, accepts: [String] = [], app: String? = nil, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> GatewayStreamHandle {
        let id = streamIDs.next()
        queue.async { [self] in
            guard case .connected = status, fd >= 0 else {
                events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")), terminal: nil))
                return
            }
            streams[id] = events
            write(.streamOpen(GatewayStreamOpen(streamID: id, target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, accepts: accepts, app: app)))
        }
        return GatewayStreamHandle(streamID: id, client: self)
    }

    fileprivate func sendStreamFrame(_ frame: StreamFrame, streamID: UInt64) {
        queue.async { [self] in
            guard streams[streamID] != nil else { return }
            write(.streamData(streamID: streamID, frame: frame.encoded()))
        }
    }

    fileprivate func closeStream(_ streamID: UInt64) {
        queue.async { [self] in
            guard streams.removeValue(forKey: streamID) != nil else { return }
            write(.streamClose(GatewayStreamClose(streamID: streamID)))
        }
    }

    /// Subscribes to `open` on a paired server. `events` runs on `queue`, in
    /// order. While connecting, or before the first connect, the open waits
    /// for the hello; when the client can't connect it gets
    /// `.ended(.failed(.gatewayUnavailable))`. `paused` opens it paused.
    func openData(target: GatewayServerTarget, open: DataOpen, paused: Bool = false, events: @escaping @Sendable (GatewayDataEvent) -> Void) -> GatewayDataHandle {
        let id = dataIDs.next()
        queue.async { [self] in
            let subscription = DataSubscription(events: events, target: target, open: open, paused: paused)
            switch status {
            case .connected where fd >= 0:
                dataSubscriptions[id] = subscription
                sendDataOpen(id, subscription)
            case .connecting, .disabled:
                dataSubscriptions[id] = subscription
                pendingDataOpens.append(id)
                beginConnecting()
            default:
                events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected."))))
            }
        }
        return GatewayDataHandle(subscriptionID: id, client: self)
    }

    private func sendDataOpen(_ id: UInt64, _ subscription: DataSubscription) {
        write(.dataOpen(GatewayDataOpen(subscriptionID: id, target: subscription.target, open: subscription.open, paused: subscription.paused)))
    }

    fileprivate func setDataPaused(_ paused: Bool, subscriptionID: UInt64) {
        queue.async { [self] in
            guard var subscription = dataSubscriptions[subscriptionID], subscription.paused != paused else { return }
            subscription.paused = paused
            dataSubscriptions[subscriptionID] = subscription
            guard !pendingDataOpens.contains(subscriptionID) else { return }
            let control = GatewayDataControl(subscriptionID: subscriptionID)
            write(paused ? .dataPause(control) : .dataResume(control))
        }
    }

    fileprivate func closeData(_ subscriptionID: UInt64) {
        queue.async { [self] in
            guard dataSubscriptions.removeValue(forKey: subscriptionID) != nil else { return }
            if let index = pendingDataOpens.firstIndex(of: subscriptionID) {
                pendingDataOpens.remove(at: index)
                return
            }
            write(.dataClose(GatewayDataControl(subscriptionID: subscriptionID)))
        }
    }

    private func sendPendingDataOpens() {
        let ids = pendingDataOpens
        pendingDataOpens.removeAll()
        for id in ids {
            guard let subscription = dataSubscriptions[id] else { continue }
            sendDataOpen(id, subscription)
        }
    }

    private func failPendingDataOpens() {
        let ids = pendingDataOpens
        pendingDataOpens.removeAll()
        for id in ids {
            dataSubscriptions.removeValue(forKey: id)?.events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected."))))
        }
    }

    private func adopt(fd: Int32) {
        self.fd = fd
        SIGPIPESuppression.apply(to: fd)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        decoder = GatewayFrameDecoder()
        // Both the read source and the writer must finish cancelling first.
        let closer = DescriptorCloser(fd: fd, holders: 2)
        let current = generation
        writer = GatewaySocketWriter(fd: fd, queue: queue, onCancelled: { closer.release() }) { [weak self] in
            guard let self, current == generation else { return }
            fail(.unavailable("The Remote Terminals helper isn't reading."))
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { closer.release() }
        readSource = source
        source.resume()
        write(.hello(GatewayHello(protocolVersion: protocolVersion, clientKind: "app", providesTokens: true)))
        let clock = clock
        let timeout = helloTimeout
        timeoutTask = Task { [weak self] in
            await clock.sleep(for: timeout)
            guard let self, !Task.isCancelled else { return }
            self.queue.async {
                guard current == self.generation, case .connecting = self.status else { return }
                self.fail(.unavailable("The Remote Terminals helper didn't answer."))
            }
        }
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            if case .versionMismatch = status {
                closeSocket()
            } else {
                fail(.unavailable("The Remote Terminals helper closed the connection."))
            }
            return
        }
        let frames: [GatewayFrame]
        do {
            frames = try decoder.append(Data(buffer[0..<count]))
        } catch {
            fail(.unavailable("The Remote Terminals helper sent a bad frame: \(error)"))
            return
        }
        for frame in frames {
            guard fd >= 0, let message = try? GatewayMessage(frame: frame) else { continue }
            handle(message)
        }
    }

    private func handle(_ message: GatewayMessage) {
        switch message {
        case .helloAck(let ack):
            guard case .connecting = status else { return }
            logger.notice("connected to the Remote Terminals helper pid=\(ack.pid, privacy: .public) key ready=\(ack.key.isReady, privacy: .public)")
            timeoutTask?.cancel()
            timeoutTask = nil
            setStatus(.connected(ack))
        case .status(let key):
            guard case .connected(var ack) = status else { return }
            ack.key = key
            setStatus(.connected(ack))
        case .error(let error) where error.code == .protocolMismatch:
            logger.error("Remote Terminals helper protocol mismatch: \(error.message, privacy: .public)")
            timeoutTask?.cancel()
            timeoutTask = nil
            setStatus(.versionMismatch(gateway: nil, app: protocolVersion))
        case .response(let response):
            guard let continuation = pending.removeValue(forKey: response.id) else {
                logger.notice("response to an unknown call \(response.id, privacy: .public); ignored")
                return
            }
            continuation.resume(returning: response.result)
        case .error(let error):
            logger.error("Remote Terminals helper error \(error.code.rawValue, privacy: .public): \(error.message, privacy: .public)")
        case .streamData(let streamID, let data):
            guard let events = streams[streamID] else { return }
            do throws(StreamFrame.DecodeError) {
                events(.frame(try StreamFrame(decoding: data)))
            } catch .unknownType {
                // Kinds are only ever added; skip one this build doesn't know.
            } catch {
                logger.notice("stream \(streamID, privacy: .public): a malformed frame was skipped")
            }
        case .streamEnded(let ended):
            streams.removeValue(forKey: ended.streamID)?(.ended(ended.reason, terminal: ended.terminal))
        case .dataOpened(let opened):
            dataSubscriptions[opened.subscriptionID]?.events(.opened(opened.opened, epoch: opened.epoch))
        case .dataPayload(let payload):
            dataSubscriptions[payload.subscriptionID]?.events(.payload(payload))
        case .dataInterrupted(let interrupted):
            dataSubscriptions[interrupted.subscriptionID]?.events(.interrupted(interrupted))
        case .dataEnded(let ended):
            dataSubscriptions.removeValue(forKey: ended.subscriptionID)?.events(.ended(ended.reason))
        case .discovery(let event):
            discoveryObservers.forEach { $0(event) }
        case .tokenRequest(let request):
            answerToken(request)
        case .hello, .request, .streamOpen, .streamClose, .dataOpen, .dataPause, .dataResume, .dataClose, .tokenResponse:
            break
        }
    }

    /// Logs the need only, never the answer's token.
    private func answerToken(_ request: GatewayTokenRequest) {
        let answerer = tokenAnswerer
        let current = generation
        logger.info("token request \(request.id, privacy: .public): \(request.need.kind, privacy: .public)")
        Task { [weak self] in
            let result = await answerer?(request) ?? .signInRequired(recent: request.need.isRecent)
            guard let self else { return }
            queue.async {
                guard current == self.generation, self.fd >= 0 else { return }
                self.write(.tokenResponse(GatewayTokenResponse(id: request.id, result: result)))
            }
        }
    }

    private func write(_ message: GatewayMessage) {
        writer?.enqueue(message.encoded())
    }

    private func closeSocket() {
        timeoutTask?.cancel()
        timeoutTask = nil
        writer?.cancel()
        writer = nil
        readSource?.cancel()
        readSource = nil
        fd = -1
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(returning: .failure(.gatewayUnavailable(reason: "The Remote Terminals helper connection closed.")))
        }
        let open = streams
        streams.removeAll()
        for events in open.values {
            events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper connection closed.")), terminal: nil))
        }
        let subscriptions = dataSubscriptions
        dataSubscriptions.removeAll()
        pendingDataOpens.removeAll()
        for subscription in subscriptions.values {
            subscription.events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper connection closed."))))
        }
    }

    private func fail(_ newStatus: Status) {
        logger.notice("Remote Terminals helper connection: \(String(describing: newStatus), privacy: .public)")
        closeSocket()
        setStatus(newStatus)
    }

    private func setStatus(_ newStatus: Status) {
        status = newStatus
        statusObservers.forEach { $0(newStatus) }
        switch newStatus {
        case .connected:
            sendPendingDataOpens()
        case .versionMismatch, .unavailable, .disabled:
            failPendingDataOpens()
        case .connecting:
            break
        }
        switch newStatus {
        case .connected, .versionMismatch, .unavailable, .disabled:
            let waiters = connectWaiters
            connectWaiters.removeAll()
            waiters.forEach { $0(newStatus) }
        case .connecting:
            break
        }
    }
}

/// Settings' main-actor view of the client.
@MainActor
@Observable
final class GatewayClientStatusModel {
    static let shared = GatewayClientStatusModel(client: .shared)

    private(set) var status: GatewayClient.Status = .disabled
    @ObservationIgnored let client: GatewayClient
    @ObservationIgnored private var observing = false

    init(client: GatewayClient) {
        self.client = client
    }

    /// Starts mirroring status; idempotent. Called from a Settings action,
    /// never from `body`.
    func observe() {
        guard !observing else { return }
        observing = true
        client.observeStatus { [weak self] status in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.status = status } }
        }
    }
}
