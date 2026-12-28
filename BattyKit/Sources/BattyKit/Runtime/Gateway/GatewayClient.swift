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
    /// Like `open(completion:)`, for a caller that may give the open up.
    /// After a cancel the completion may still come, or never.
    func open(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (_ fd: Int32?, _ reason: String?) -> Void)
}

nonisolated extension GatewayChannelOpening {
    func open(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, String?) -> Void) {
        open(completion: completion)
    }
}

/// Looks up BattyGateway's Mach service (launchd starts it on demand), checks
/// its code signature and asks it for a socket.
nonisolated struct XPCGatewayChannelOpener: GatewayChannelOpening {
    let machServiceName: String

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        open(cancellation: ChannelOpenCancellation(), completion: completion)
    }

    func open(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, String?) -> Void) {
        nonisolated(unsafe) let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.remoteObjectInterface = XPCInterfaces.gatewayBootstrap
        OutgoingCodeSigningEnforcement.apply(to: connection, context: "GatewayClient")
        let once = HostOnce()
        connection.invalidationHandler = { @Sendable in
            if once.claim() { completion(nil, "The Remote Terminals helper isn't available.") }
        }
        connection.resume()
        cancellation.onCancel { connection.invalidate() }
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
    /// The server stopped answering, or answers again. The stream stays open.
    case silence(Bool)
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

    /// Whether every frame sent so far has been handed to the server's connection. Only for a
    /// helper that says `confirmsSends`.
    func flushed() async -> Bool {
        do throws(GatewayCallError) { return try await client.call(.streamFlush(streamID: streamID)) == .done } catch { return false }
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

    /// While the helper is unavailable this fails, and connects at once.
    func request(_ request: DataRequest) async throws(GatewayCallError) -> JSONValue {
        client.connectForRequest(subscriptionID)
        guard case .dataResponse(let value) = try await client.call(.dataRequest(subscriptionID: subscriptionID, request)) else {
            throw .other("The data request got an unexpected reply.")
        }
        return value
    }
}

/// The app's connection to BattyGateway (#0827): hello/status, calls and
/// terminal streams and data subscriptions. All state lives on `queue`.
///
/// Data subscriptions outlive a lost connection: they are interrupted, then
/// opened again, in the order they were made. While one that isn't paused
/// waits, the client reconnects by itself (`scheduleRetryIfWanted()`).
/// Otherwise a lost connection is not retried; `start()` or
/// `awaitConnected()` reconnects. Every caller shares one attempt.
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
            return UITestGatewayChannelOpener(scenario: scenario, options: UITestGatewayOptions(environment: environment))
        }
        let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) ?? .prod
        return XPCGatewayChannelOpener(machServiceName: ServiceNames.gatewayMachService(for: variant))
    }

    let queue = DispatchQueue(label: "co.sstools.Batty.GatewayClient")
    private let opener: any GatewayChannelOpening
    private let clock: any SchedulingClock
    /// For the time limit of one attempt. Separate, so that a test can move
    /// it without releasing a retry.
    private let attemptClock: any SchedulingClock
    private let helloTimeout: Duration
    private let protocolVersion: Int
    private var status: Status = .disabled
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var decoder = GatewayFrameDecoder()
    private var generation = 0
    private var timeoutTask: Task<Void, Never>?
    private var openCancellation: ChannelOpenCancellation?
    private var statusObservers: [@Sendable (Status) -> Void] = []
    private var discoveryObservers: [@Sendable (GatewayDiscoveryEvent) -> Void] = []
    private var pending: [UInt64: CheckedContinuation<GatewayResult, Never>] = [:]
    private var writer: GatewaySocketWriter?
    private var streams: [UInt64: @Sendable (GatewayStreamEvent) -> Void] = [:]
    private var dataSubscriptions: [UInt64: DataSubscription] = [:]
    /// Subscriptions to open, in order, once connected: those made since the
    /// connection was lost and those it interrupted. Nothing else is written
    /// for an id while it is here.
    private var pendingDataOpens: [UInt64] = []
    /// The wait before the next attempt, only in `.unavailable`.
    private var retryTask: Task<Void, Never>?
    /// Failed attempts and dropped connections since the last healthy connection.
    private var failedAttempts = 0
    private var connectedAt: Date?
    /// A connection that lasted this long starts the backoff again at 1 s.
    private static let healthyAfter: TimeInterval = 10
    private var connectWaiters: [(Status) -> Void] = []
    /// Answers the gateway's token requests for bound servers; set once by the app. Never
    /// presents UI. Unset, every request is answered `signInRequired`.
    private var tokenAnswerer: (@Sendable (GatewayTokenRequest) async -> GatewayTokenResponse.Result)?
    private let callIDs = CallIDs()
    /// By the server's pin.
    private let instances = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    /// By the server's pin; empty for a server from before capabilities.
    private let capabilities = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])
    /// The terminals whose program the server names, by its pin.
    private let namedPrograms = OSAllocatedUnfairLock<[String: Set<String>]>(initialState: [:])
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

    /// `helloTimeout` is one attempt's limit, from asking for the socket to
    /// the helper's `helloAck`. `attemptClock` is `clock` unless given.
    init(opener: any GatewayChannelOpening, clock: any SchedulingClock = SystemClock(), attemptClock: (any SchedulingClock)? = nil, helloTimeout: Duration = .seconds(5), protocolVersion: Int = GatewayProtocolVersion.current) {
        self.opener = opener
        self.clock = clock
        self.attemptClock = attemptClock ?? clock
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
        cancelRetry()
        setStatus(.connecting)
        generation += 1
        let current = generation
        logger.notice("connecting to the Remote Terminals helper")
        startAttemptLimit(generation: current)
        let cancellation = ChannelOpenCancellation()
        openCancellation = cancellation
        opener.open(cancellation: cancellation) { [weak self] fd, reason in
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

    /// The helper can take the open and never answer it, or hand over its
    /// socket and never answer the hello.
    private func startAttemptLimit(generation current: Int) {
        let clock = attemptClock
        let limit = helloTimeout
        timeoutTask = Task { [weak self] in
            await clock.sleep(uptime: limit)
            guard let self, !Task.isCancelled else { return }
            self.queue.async {
                guard current == self.generation, case .connecting = self.status else { return }
                self.fail(.unavailable("The Remote Terminals helper didn't answer."))
            }
        }
    }

    private func endAttempt() {
        timeoutTask?.cancel()
        timeoutTask = nil
        openCancellation?.cancel()
        openCancellation = nil
    }

    func stop() {
        queue.async { [self] in
            generation += 1
            cancelRetry()
            failedAttempts = 0
            connectedAt = nil
            closeSocket()
            setStatus(.disabled)
        }
    }

    func passesStartIDs() async -> Bool? { await acknowledgement()?.passesStartIDs }

    func passesInputNotTyped() async -> Bool { await acknowledgement()?.passesInputNotTyped ?? false }

    func passesRestartGuards() async -> Bool? { await acknowledgement()?.passesRestartGuards }

    /// The connected helper's.
    private func acknowledgement() async -> GatewayHelloAck? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let ack: GatewayHelloAck? = if case .connected(let ack) = status { ack } else { nil }
                continuation.resume(returning: ack)
            }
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
                    guard case .connected(let ack) = status, fd >= 0 else {
                        continuation.resume(returning: .failure(.helperNotConnected))
                        return
                    }
                    // It would close the connection of every Tab.
                    guard ack.takesRunCalls || !call.isRunCall else {
                        logger.notice("\(call.kind, privacy: .public) not sent: the helper is too old")
                        continuation.resume(returning: .failure(.helperTooOld))
                        return
                    }
                    if case .streamFlush = call, !ack.confirmsSends {
                        continuation.resume(returning: .failure(.helperTooOld))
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
        case .success(let reply):
            if case .info(let target) = call, case .info(let info) = reply {
                instances.withLock { $0[target.pin] = info.instanceID }
                capabilities.withLock { $0[target.pin] = info.capabilities ?? [] }
            }
            switch (call, reply) {
            case (.terminals(let target, let labels), .terminals(let list)):
                notePrograms(list, isAll: labels.isEmpty, pin: target.pin)
            case (_, .created(let terminal, _)):
                if let target = call.target { notePrograms([terminal], isAll: false, pin: target.pin) }
            default: break
            }
            if case .servers(let servers) = reply {
                capabilities.withLock { for server in servers { if let details = server.details { $0[server.pin] = details.capabilities ?? [] } } }
            }
            return reply
        case .failure(let error): throw error
        }
    }

    /// `ServerInfo.instanceID` as the server last said it, nil when nothing here has asked yet.
    func lastInstanceID(pin: String) -> String? {
        instances.withLock { $0[pin] }
    }

    func offers(_ capability: String, pin: String) -> Bool {
        capabilities.withLock { $0[pin]?.contains(capability) == true }
    }

    func namesProgram(terminalID: String, pin: String) -> Bool {
        namedPrograms.withLock { $0[pin]?.contains(terminalID) == true }
    }

    private func notePrograms(_ list: [TerminalInfo], isAll: Bool, pin: String) {
        let named = Set(list.filter { $0.executable != nil }.map(\.id))
        namedPrograms.withLock { $0[pin] = isAll ? named : ($0[pin] ?? []).subtracting(list.map(\.id)).union(named) }
    }

    /// Calls waiting for an answer; for tests.
    func pendingCallCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: pending.count) }
        }
    }

    /// Opens a terminal stream. `events` runs on `queue`, in order; while not
    /// connected it gets `.ended(.failed(.gatewayUnavailable))` at once.
    func openStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool = false, since: UInt64? = nil, resume: Bool = false, accepts: [String] = [], app: String? = nil, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> GatewayStreamHandle {
        let id = streamIDs.next()
        queue.async { [self] in
            guard case .connected = status, fd >= 0 else {
                events(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")), terminal: nil))
                return
            }
            streams[id] = events
            write(.streamOpen(GatewayStreamOpen(streamID: id, target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, resume: resume, accepts: accepts, app: app)))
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
    /// order. While not connected the open waits for the hello, and connects
    /// if nothing does; opened paused while the helper is unavailable, it
    /// waits for a resume or another caller to connect. A failed attempt or a
    /// lost connection gives `.interrupted`. Only `stop()` and a protocol
    /// mismatch give `.ended(.failed(.gatewayUnavailable))`. `paused` opens it
    /// paused.
    func openData(target: GatewayServerTarget, open: DataOpen, paused: Bool = false, events: @escaping @Sendable (GatewayDataEvent) -> Void) -> GatewayDataHandle {
        let id = dataIDs.next()
        queue.async { [self] in
            let subscription = DataSubscription(events: events, target: target, open: open, paused: paused)
            switch status {
            case .connected:
                dataSubscriptions[id] = subscription
                sendDataOpen(id, subscription)
            case .connecting, .disabled:
                dataSubscriptions[id] = subscription
                pendingDataOpens.append(id)
                beginConnecting()
            case .unavailable:
                dataSubscriptions[id] = subscription
                pendingDataOpens.append(id)
                if !paused { beginConnecting() }
            case .versionMismatch:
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
            guard !pendingDataOpens.contains(subscriptionID) else {
                if case .unavailable = status {
                    paused ? cancelRetryIfUnwanted() : beginConnecting()
                }
                return
            }
            let control = GatewayDataControl(subscriptionID: subscriptionID)
            write(paused ? .dataPause(control) : .dataResume(control))
        }
    }

    fileprivate func closeData(_ subscriptionID: UInt64) {
        queue.async { [self] in
            guard dataSubscriptions.removeValue(forKey: subscriptionID) != nil else { return }
            if let index = pendingDataOpens.firstIndex(of: subscriptionID) {
                pendingDataOpens.remove(at: index)
                cancelRetryIfUnwanted()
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

    /// A view's own request is a reason to connect now rather than at the
    /// next retry.
    fileprivate func connectForRequest(_ subscriptionID: UInt64) {
        queue.async { [self] in
            guard case .unavailable = status, dataSubscriptions[subscriptionID]?.paused == false else { return }
            beginConnecting()
        }
    }

    /// Every subscription waits to be opened again on the next connection.
    private func interruptDataSubscriptions(reason: String) {
        pendingDataOpens = dataSubscriptions.keys.sorted()
        for id in pendingDataOpens {
            guard let subscription = dataSubscriptions[id] else { continue }
            subscription.events(.interrupted(GatewayDataInterrupted(
                subscriptionID: id, error: .gatewayUnavailable(reason: reason), attempt: failedAttempts, retrying: !subscription.paused)))
        }
    }

    private func endDataSubscriptions(reason: String) {
        let subscriptions = dataSubscriptions.sorted { $0.key < $1.key }
        dataSubscriptions.removeAll()
        pendingDataOpens.removeAll()
        for (_, subscription) in subscriptions {
            subscription.events(.ended(.failed(.gatewayUnavailable(reason: reason))))
        }
    }

    // MARK: Reconnecting for data subscriptions

    private var wantsConnection: Bool {
        dataSubscriptions.values.contains { !$0.paused }
    }

    /// Connects again after 1 to 30 s, only while a subscription that isn't
    /// paused waits for the helper.
    private func scheduleRetryIfWanted() {
        guard case .unavailable = status, retryTask == nil, wantsConnection else { return }
        let delay = RemoteRetryPolicy.backoffDelay(attempt: failedAttempts - 1)
        let current = generation
        let clock = clock
        logger.notice("Remote Terminals helper attempt \(self.failedAttempts, privacy: .public) failed; retrying in \(delay, privacy: .public) s")
        retryTask = Task { [weak self] in
            await clock.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.queue.async {
                guard current == self.generation, case .unavailable = self.status, self.wantsConnection else { return }
                self.beginConnecting()
            }
        }
    }

    /// For tests: a retry just scheduled may not have reached the clock yet.
    var isRetryScheduled: Bool { queue.sync { retryTask != nil } }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func cancelRetryIfUnwanted() {
        guard retryTask != nil, !wantsConnection else { return }
        cancelRetry()
        logger.notice("no visible view needs the Remote Terminals helper; not retrying")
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
        write(.hello(GatewayHello(protocolVersion: protocolVersion, clientKind: "app", providesTokens: true, hearsSilence: true)))
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        let readError = count < 0 ? errno : 0
        if readError == EAGAIN || readError == EINTR { return }
        guard count > 0 else {
            let wasConnected = if case .connected = status { true } else { false }
            logger.notice("Remote Terminals helper read ended: result=\(count, privacy: .public) errno=\(readError, privacy: .public) generation=\(self.generation, privacy: .public) connected=\(wasConnected, privacy: .public)")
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
            endAttempt()
            connectedAt = clock.now
            setStatus(.connected(ack))
        case .status(let key):
            guard case .connected(var ack) = status else { return }
            ack.key = key
            setStatus(.connected(ack))
        case .error(let error) where error.code == .protocolMismatch:
            logger.error("Remote Terminals helper protocol mismatch: \(error.message, privacy: .public)")
            endAttempt()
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
        case .streamSilence(let silence):
            streams[silence.streamID]?(.silence(silence.silent))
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
        endAttempt()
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
    }

    private func fail(_ newStatus: Status) {
        logger.notice("Remote Terminals helper connection: \(String(describing: newStatus), privacy: .public)")
        if let connectedAt, clock.now.timeIntervalSince(connectedAt) >= Self.healthyAfter { failedAttempts = 0 }
        connectedAt = nil
        failedAttempts += 1
        closeSocket()
        setStatus(newStatus)
        scheduleRetryIfWanted()
    }

    private func setStatus(_ newStatus: Status) {
        status = newStatus
        statusObservers.forEach { $0(newStatus) }
        switch newStatus {
        case .connected:
            sendPendingDataOpens()
        case .unavailable(let reason):
            interruptDataSubscriptions(reason: reason)
        case .versionMismatch:
            endDataSubscriptions(reason: "The Remote Terminals helper isn't connected.")
        case .disabled:
            endDataSubscriptions(reason: "The Remote Terminals helper connection closed.")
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
