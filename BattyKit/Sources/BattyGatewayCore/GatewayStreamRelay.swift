// GatewayStreamRelay.swift

import BattyXPCCore
import BelfryClient
import BelfryProtocol
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayStreamRelay")

/// Relays one Belfry terminal stream to one app stream id. Frames go to the
/// app through `deliver`, which returns only once the app's socket has room,
/// so a slow app pauses the pull from Belfry instead of piling up output.
///
/// Logs carry the stream id, the terminal id, the pin prefix and the end
/// reason: never frame bytes, titles or directories.
public nonisolated final class GatewayStreamRelay: @unchecked Sendable {
    public typealias Deliver = @Sendable (_ frame: Data) async -> Bool

    public let streamID: UInt64
    private let open: GatewayStreamOpen
    private let clientName: String
    private let relay: GatewayRelay
    private let deliver: Deliver
    private let onEnd: @Sendable (GatewayStreamEnded) -> Void
    private let liveness: GatewayLiveness
    private let onSilence: @Sendable (Bool) -> Void
    /// Set while the stream is live.
    private var watch: GatewayLiveness.Watch?
    /// Set from the attach until the stream is live.
    private var replayPings: GatewayLiveness.Watch?
    private let maxFrameLength: Int
    private let lock = NSLock()
    private var stream: (any BelfryStreaming)?
    /// Where `stream` was opened, until its first frame.
    private var unanswered: GatewayRelay.Resolved?
    private var pump: Task<Void, Never>?
    private var sendTail: Task<Void, Never>?
    private var closed = false
    private var sendFailed = false
    /// Frames the app sent before the stream was opened.
    private var early: [StreamFrame] = []
    private let capabilityAsks: GatewayCapabilityAsks

    /// `deliver` returns false when the app is gone; `onEnd` runs once unless
    /// `close()` came first. `capabilityAsks` and `liveness` are shared by a gateway's streams.
    /// `onSilence` says when a live stream's server stops answering, and when it answers again;
    /// it may only queue. `clientName` is the app's name on its servers.
    public init(open: GatewayStreamOpen, clientName: String, relay: GatewayRelay, maxFrameLength: Int = Int(GatewayFrame.maxFrameLength), deliver: @escaping Deliver, capabilityAsks: GatewayCapabilityAsks, liveness: GatewayLiveness,
                onSilence: @escaping @Sendable (Bool) -> Void = { _ in }, onEnd: @escaping @Sendable (GatewayStreamEnded) -> Void) {
        self.streamID = open.streamID
        self.open = open
        self.clientName = clientName
        self.relay = relay
        self.maxFrameLength = maxFrameLength
        self.deliver = deliver
        self.capabilityAsks = capabilityAsks
        self.liveness = liveness
        self.onSilence = onSilence
        self.onEnd = onEnd
    }

    private var logPrefix: String {
        "stream \(streamID) terminal \(open.terminalID) server \(open.target.pin.prefix(8))"
    }

    /// With several addresses, looks for one that answers first: a stream to a silent one would
    /// take a minute to fail. Frames that the app sends meanwhile are kept in `early`.
    public func start() {
        let ask = capabilityAsk()
        guard ask != nil || relay.needsSearch(open.target) else { return openStream() }
        if ask != nil { logger.notice("\(self.logPrefix, privacy: .public) asking for the server's details first") }
        lock.withLock {
            guard !closed else { return }
            pump = Task { [self] in
                await ask?.value
                if !isClosed, case .failure(let error) = await relay.locate(open.target) {
                    logger.notice("\(self.logPrefix, privacy: .public) not opened: \(GatewayRelay.summary(error), privacy: .public)")
                    return end(.failed(error), terminal: nil)
                }
                openStream()
            }
        }
    }

    /// What to wait for when the app wants a client-defined kind that the stored details don't
    /// offer. They can be from before the server was updated, since only an `info` call renews
    /// them. The answer is stored, and the attach reads it from there. No answer changes nothing.
    private func capabilityAsk() -> Task<Void, Never>? {
        guard open.role == .controller, open.accepts.contains(where: Self.isClientDefined),
              case .success(let resolved) = relay.resolve(open.target),
              !storedCapabilities(resolved).contains(ServerCapability.clientRequests) else { return nil }
        let pin = resolved.pin.hex
        return capabilityAsks.ask(pin: pin, at: relay.now()) { [relay] in await relay.refreshInfo(pinHex: pin) }
    }

    /// A kind Belfry only carries (`batty/1`), not one of its own (`open/1`).
    private static func isClientDefined(_ token: String) -> Bool {
        ClientKindRequests.kindProblem(token) == nil
    }

    private func storedCapabilities(_ resolved: GatewayRelay.Resolved) -> [String] {
        relay.store.server(pinHex: resolved.pin.hex)?.details?.capabilities ?? []
    }

    private func openStream() {
        guard !isClosed else { return }
        switch relay.resolve(open.target) {
        case .failure(let error):
            logger.notice("\(self.logPrefix, privacy: .public) not opened: \(GatewayRelay.summary(error), privacy: .public)")
            onEnd(GatewayStreamEnded(streamID: streamID, reason: .failed(error)))
        case .success(let resolved):
            // Belfry refuses the flag with an observer attach.
            let ifUncontrolled = open.ifUncontrolled && open.role == .controller
            let replay = open.since.flatMap { since in offersReplayTruncation(resolved) ? StreamReplayRequest(since: since, resume: open.resume) : nil }
            let advertisement = advertisement(resolved)
            // Also without asking whether the server takes it: an older one ignores it.
            let name = open.role == .controller ? GatewayStreamName.of(terminalID: open.terminalID, client: clientName) : nil
            let stream = resolved.client.openStream(open.terminalID, role: open.role, ifUncontrolled: ifUncontrolled, replay: replay, advertisement: advertisement, name: name)
            let started = lock.withLock { () -> Bool in
                guard !closed else { return false }
                self.stream = stream
                unanswered = resolved
                for frame in early { sendLocked(frame, bytes: 0, on: stream) }
                early = []
                // Belfry's server drops a stream when it hears nothing from this side for about
                // 30 s, also while it still sends a large replay on a slow link. Not from the first
                // frame on: that one can take long too, when many streams share the link.
                replayPings = liveness.watch(server: open.target.pin, rule: .keepOpen, ping: { try await stream.ping() }, giveUp: {})
                return true
            }
            guard started else {
                stream.close()
                return
            }
            logger.notice("\(self.logPrefix, privacy: .public) opening as \(self.open.role.rawValue, privacy: .public)\(ifUncontrolled ? " ifUncontrolled" : "", privacy: .public)\(replay.map { $0.resume ? " resume" : " since" } ?? "", privacy: .public)\(advertisement != nil ? " accepts" : "", privacy: .public) at \(resolved.address.host, privacy: .public)")
            let task = Task { [self] in await run(stream, resolved: resolved) }
            lock.withLock { pump = task }
        }
    }

    /// Whether the server's last known `ServerInfo` lists
    /// `stream.replayTruncation`. A server that refuses `since` (one whose
    /// provider doesn't count output) leaves it out, so `since` goes only
    /// where it is known to be taken; unknown details count as absent.
    private func offersReplayTruncation(_ resolved: GatewayRelay.Resolved) -> Bool {
        storedCapabilities(resolved).contains(ServerCapability.streamReplayTruncation)
    }

    /// The app's accepted client-request tokens, for a controller attach,
    /// limited to those the server's last known `ServerInfo` lists, or, for a
    /// client-defined kind, which Belfry never lists by name, to a server
    /// that passes such requests on. Nil when none remain (an observer never
    /// advertises).
    private func advertisement(_ resolved: GatewayRelay.Resolved) -> ClientAdvertisement? {
        guard open.role == .controller, !open.accepts.isEmpty else { return nil }
        let offered = storedCapabilities(resolved)
        let accepts = open.accepts.filter { token in
            offered.contains(Self.isClientDefined(token) ? ServerCapability.clientRequests : token)
        }
        return accepts.isEmpty ? nil : ClientAdvertisement(accepts: accepts, app: open.app)
    }

    /// One `StreamFrame` from the app, sent in arrival order.
    public func send(_ frameData: Data) {
        guard let frame = try? StreamFrame(decoding: frameData) else {
            logger.debug("\(self.logPrefix, privacy: .public): undecodable frame from the app ignored")
            return
        }
        lock.withLock {
            guard !closed else { return }
            guard let stream else {
                early.append(frame)
                return
            }
            sendLocked(frame, bytes: frameData.count, on: stream)
        }
    }

    private func sendLocked(_ frame: StreamFrame, bytes: Int, on stream: any BelfryStreaming) {
        let previous = sendTail
        let watch = watch
        watch?.queued(bytes, typed: Self.isTyping(frame))
        sendTail = Task { [streamID, weak self] in
            await previous?.value
            do {
                try await stream.send(frame)
            } catch {
                // The receive side ends the stream when the socket is gone.
                self?.noteSendFailed()
                logger.notice("stream \(streamID, privacy: .public): a send failed: \(String(describing: type(of: error)), privacy: .public)")
            }
            watch?.written(bytes)
        }
    }

    private func noteSendFailed() { lock.withLock { sendFailed = true } }

    /// Waits until the frames sent so far have been handed to the server's connection. False when
    /// one of them wasn't, nothing was sent, or the stream has been closed, also while this waited.
    func flushed() async -> Bool {
        guard let tail = lock.withLock({ sendTail }) else { return false }
        await tail.value
        return lock.withLock { !closed && !sendFailed }
    }

    private static func isTyping(_ frame: StreamFrame) -> Bool {
        switch frame {
        case .input, .sequencedInput: true
        default: false
        }
    }

    /// Detaches; never terminates. An address the app gave up on before it
    /// said anything no longer counts as one that answered, so the next stream
    /// looks for the server.
    public func close() {
        let (stream, pump, sendTail, unanswered) = lock.withLock { () -> ((any BelfryStreaming)?, Task<Void, Never>?, Task<Void, Never>?, GatewayRelay.Resolved?) in
            guard !closed else { return (nil, nil, nil, nil) }
            closed = true
            return (self.stream, self.pump, self.sendTail, self.unanswered)
        }
        endWatch()
        if let unanswered { relay.reachability.failed(unanswered.address, pin: unanswered.pin) }
        pump?.cancel()
        sendTail?.cancel()
        if let stream {
            logger.notice("\(self.logPrefix, privacy: .public) detached")
            stream.close()
        }
    }

    /// Hex `KeyPin` of the stream's server.
    public var pin: String { open.target.pin }

    /// The server was unpaired: detaches and reports `notPaired`.
    public func endNotPaired() {
        detach(ending: .notPaired(pin: open.target.pin))
    }

    /// This connection is dead, but the server answered on another one a moment ago, so its
    /// address stays known as one that works and the app's next stream goes there.
    private func endSilent() {
        detach(ending: GatewayCallError(URLError(.timedOut)))
    }

    private func detach(ending error: GatewayCallError) {
        let (stream, pump, sendTail) = lock.withLock { (self.stream, self.pump, self.sendTail) }
        end(.failed(error), terminal: nil)
        pump?.cancel()
        sendTail?.cancel()
        stream?.close()
    }

    /// The task that prepares, then runs the stream; for tests.
    var pumpTask: Task<Void, Never>? { lock.withLock { pump } }

    private var isClosed: Bool { lock.withLock { closed } }

    /// Only once the replay is done. Until then the Tab says that it connects, and a large replay
    /// on a slow link holds a pong back.
    private func startWatch(_ stream: any BelfryStreaming) {
        lock.withLock {
            guard !closed, watch == nil else { return }
            // After the new watch has begun, so that the rounds go on without a gap.
            defer {
                replayPings?.end()
                replayPings = nil
            }
            watch = liveness.watch(
                server: open.target.pin,
                rule: .askServer(answers: { [relay, target = open.target] in await relay.answers(target) }),
                ping: { try await stream.ping() },
                silence: { [weak self] silent in self?.silenceChanged(silent) },
                giveUp: { [weak self] in self?.endSilent() }
            )
        }
    }

    private func silenceChanged(_ silent: Bool) {
        logger.notice("\(self.logPrefix, privacy: .public) \(silent ? "server silent" : "server answers again", privacy: .public)")
        onSilence(silent)
    }

    private func endWatch() {
        let ended = lock.withLock {
            defer { (watch, replayPings) = (nil, nil) }
            return [watch, replayPings]
        }
        for watch in ended { watch?.end() }
    }

    private func run(_ stream: any BelfryStreaming, resolved: GatewayRelay.Resolved) async {
        var replayDone = false
        var sawExit = false
        var refusal: String?
        var refusedReplay = false
        var failure: (any Error)?
        var answered = false
        defer { endWatch() }
        do {
            for try await frame in stream.frames {
                let watch = lock.withLock { watch }
                watch?.delivering()
                if !answered {
                    answered = true
                    lock.withLock { unanswered = nil }
                }
                switch frame {
                case .replayEnd:
                    replayDone = true
                    logger.notice("\(self.logPrefix, privacy: .public) live")
                    relay.reachability.answered(resolved.address, pin: resolved.pin)
                    do {
                        try relay.store.recordSuccess(pin: resolved.pin, address: resolved.address, at: relay.now())
                    } catch {
                        logger.error("\(self.logPrefix, privacy: .public): couldn't record a success: \(String(describing: error), privacy: .public)")
                    }
                case .exited(let code, _):
                    sawExit = true
                    logger.notice("\(self.logPrefix, privacy: .public) exited code=\(code, privacy: .public)")
                case .error(let text) where !replayDone:
                    refusal = text
                case .refusal where !replayDone:
                    refusedReplay = true
                default:
                    break
                }
                let data = frame.encoded()
                let length = 1 + GatewayStreamData.headerLength + data.count
                guard length <= maxFrameLength else {
                    logger.error("\(self.logPrefix, privacy: .public): a frame of \(length, privacy: .public) bytes is over the limit")
                    stream.close()
                    end(.failed(.responseTooLarge(bytes: length)), terminal: nil)
                    return
                }
                guard await deliver(data) else {
                    stream.close()
                    return
                }
                watch?.delivered()
                if case .replayEnd = frame { startWatch(stream) }
            }
        } catch {
            failure = error
        }
        guard !isClosed else { return }
        if let failure, !(failure is BelfryStreamEnd) { relay.reachability.failed(resolved.address, pin: resolved.pin) }
        if replayDone {
            if failure == nil || sawExit {
                end(.finished, terminal: nil)
            } else {
                end(.failed(GatewayCallError(failure!)), terminal: nil)
            }
            return
        }
        // Belfry sends an `error` frame before a 4002 close, so this comes before the refusal.
        if case .controlled? = failure as? BelfryStreamEnd {
            end(.controlled, terminal: nil)
            return
        }
        // Belfry sends an `error` frame before a 4003 or 4004 close too; a
        // release or a displacement is a stop, not a refusal, and the
        // terminal is known to still run.
        if case .closed(let code, _)? = failure as? BelfryStreamEnd,
           code == BelfryCloseCode.detached || code == BelfryCloseCode.displaced {
            end(.failed(GatewayCallError(failure!)), terminal: nil)
            return
        }
        // A server restarting in place: the list lookup below would fail
        // during the switch and hide the close code the app reconnects on.
        if case .tryAgainLater? = failure as? BelfryStreamEnd, refusal == nil {
            end(.failed(GatewayCallError(failure!)), terminal: nil)
            return
        }
        // The list lookup below would fail with a lost connection, which says less.
        if let failure, GatewayCallError(failure).isUnpairedClose {
            end(.failed(GatewayCallError(failure)), terminal: nil)
            return
        }
        // Belfry sends a `refusal` frame only when it refuses a `since` or
        // `resume`, on a terminal it knows; the frame is relayed, and the app
        // decides how to reattach by its typed reason, so this skips the lookup.
        if let refusal, refusedReplay {
            endRefused(refusal)
            return
        }
        // The handshake's status isn't exposed, and Belfry refuses an unknown
        // id the same way as any other attach (an `error` frame, then 1008),
        // so ask the server what it knows.
        let streamError = failure.map { GatewayCallError($0) } ?? .other("The stream closed before its replay.")
        // At every address, not only the stream's: that one may be gone after a
        // network change. The one that answers is recorded, so the next stream
        // goes there.
        switch await relay.perform(.terminals(open.target, labels: [:])) {
        case .success(.terminals(let list)):
            if let terminal = list.first(where: { $0.id == open.terminalID }) {
                if let refusal {
                    endRefused(refusal)
                } else {
                    end(.failed(streamError), terminal: terminal)
                }
            } else {
                end(.gone, terminal: nil)
            }
        case .failure(let error):
            if let refusal {
                endRefused(refusal)
            } else {
                end(.failed(error), terminal: nil)
            }
        case .success:
            end(.failed(streamError), terminal: nil)
        }
    }

    private func endRefused(_ refusal: String) {
        logger.notice("\(self.logPrefix, privacy: .public) refused: \(refusal, privacy: .private)")
        end(.refused(refusal), terminal: nil)
    }

    private func end(_ reason: GatewayStreamEnded.Reason, terminal: TerminalInfo?) {
        let first = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard first else { return }
        endWatch()
        let summary: String = switch reason {
        case .finished: "finished"
        case .refused: "refused"
        case .gone: "gone"
        case .controlled: "controlled"
        case .failed(let error): "failed \(GatewayRelay.summary(error))"
        }
        logger.notice("\(self.logPrefix, privacy: .public) ended: \(summary, privacy: .public)")
        onEnd(GatewayStreamEnded(streamID: streamID, reason: reason, terminal: terminal))
    }
}

/// Asks a server for its details because an attach missed a capability. Shared by a gateway's
/// streams, so that Tabs that attach together wait for one ask, and a server that is simply older
/// isn't asked on every attach.
public nonisolated final class GatewayCapabilityAsks: @unchecked Sendable {
    static let interval: TimeInterval = 600
    /// How long an attach waits before it goes on without an answer.
    static let bound: Duration = .seconds(5)
    private let clock: any GatewayClock
    private let lock = NSLock()
    private var asked: [String: Date] = [:]
    private var running: [String: Task<Void, Never>] = [:]

    public init(clock: any GatewayClock) {
        self.clock = clock
    }

    /// The ask in progress, or a new one; nil when the server was asked a short while ago. A
    /// stream that closes doesn't end it, since others may wait for it too.
    func ask(pin: String, at now: Date, _ refresh: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        lock.withLock {
            if let task = running[pin] { return task }
            // A time in the future means that the clock was set back.
            if let last = asked[pin], (0..<Self.interval).contains(now.timeIntervalSince(last)) { return nil }
            asked[pin] = now
            let task = Task { [self, clock] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await refresh() }
                    group.addTask { await clock.sleep(for: Self.bound) }
                    await group.next()
                    group.cancelAll()
                }
                lock.withLock { _ = running.removeValue(forKey: pin) }
            }
            running[pin] = task
            return task
        }
    }
}
