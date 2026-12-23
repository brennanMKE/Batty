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
    private let relay: GatewayRelay
    private let deliver: Deliver
    private let onEnd: @Sendable (GatewayStreamEnded) -> Void
    private let maxFrameLength: Int
    private let lock = NSLock()
    private var stream: (any BelfryStreaming)?
    private var pump: Task<Void, Never>?
    private var sendTail: Task<Void, Never>?
    private var closed = false

    /// `deliver` returns false when the app is gone; `onEnd` runs once unless
    /// `close()` came first.
    public init(open: GatewayStreamOpen, relay: GatewayRelay, maxFrameLength: Int = Int(GatewayFrame.maxFrameLength), deliver: @escaping Deliver, onEnd: @escaping @Sendable (GatewayStreamEnded) -> Void) {
        self.streamID = open.streamID
        self.open = open
        self.relay = relay
        self.maxFrameLength = maxFrameLength
        self.deliver = deliver
        self.onEnd = onEnd
    }

    private var logPrefix: String {
        "stream \(streamID) terminal \(open.terminalID) server \(open.target.pin.prefix(8))"
    }

    public func start() {
        switch relay.resolve(open.target) {
        case .failure(let error):
            logger.notice("\(self.logPrefix, privacy: .public) not opened: \(GatewayRelay.summary(error), privacy: .public)")
            onEnd(GatewayStreamEnded(streamID: streamID, reason: .failed(error)))
        case .success(let resolved):
            // Belfry refuses the flag with an observer attach.
            let ifUncontrolled = open.ifUncontrolled && open.role == .controller
            let replay = open.since.flatMap { since in offersReplayTruncation(resolved) ? StreamReplayRequest(since: since, resume: open.resume) : nil }
            let advertisement = advertisement(resolved)
            let stream = resolved.client.openStream(open.terminalID, role: open.role, ifUncontrolled: ifUncontrolled, replay: replay, advertisement: advertisement)
            let started = lock.withLock { () -> Bool in
                guard !closed else { return false }
                self.stream = stream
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
        relay.store.server(pinHex: resolved.pin.hex)?.details?.capabilities?.contains(ServerCapability.streamReplayTruncation) ?? false
    }

    /// The app's accepted client-request tokens, for a controller attach,
    /// limited to those the server's last known `ServerInfo` lists; nil when
    /// none remain (an observer never advertises).
    private func advertisement(_ resolved: GatewayRelay.Resolved) -> ClientAdvertisement? {
        guard open.role == .controller, !open.accepts.isEmpty else { return nil }
        let offered = relay.store.server(pinHex: resolved.pin.hex)?.details?.capabilities ?? []
        let accepts = open.accepts.filter(offered.contains)
        return accepts.isEmpty ? nil : ClientAdvertisement(accepts: accepts, app: open.app)
    }

    /// One `StreamFrame` from the app, sent in arrival order.
    public func send(_ frameData: Data) {
        guard let frame = try? StreamFrame(decoding: frameData) else {
            logger.debug("\(self.logPrefix, privacy: .public): undecodable frame from the app ignored")
            return
        }
        lock.withLock {
            guard !closed, let stream else { return }
            let previous = sendTail
            sendTail = Task { [streamID] in
                await previous?.value
                do {
                    try await stream.send(frame)
                } catch {
                    // The receive side ends the stream when the socket is gone.
                    logger.notice("stream \(streamID, privacy: .public): a send failed: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
    }

    /// Detaches; never terminates.
    public func close() {
        let (stream, pump, sendTail) = lock.withLock { () -> ((any BelfryStreaming)?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !closed else { return (nil, nil, nil) }
            closed = true
            return (self.stream, self.pump, self.sendTail)
        }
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
        let (stream, pump, sendTail) = lock.withLock { (self.stream, self.pump, self.sendTail) }
        end(.failed(.notPaired(pin: open.target.pin)), terminal: nil)
        pump?.cancel()
        sendTail?.cancel()
        stream?.close()
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func run(_ stream: any BelfryStreaming, resolved: GatewayRelay.Resolved) async {
        var replayDone = false
        var sawExit = false
        var refusal: String?
        var refusedReplay = false
        var failure: (any Error)?
        do {
            for try await frame in stream.frames {
                switch frame {
                case .replayEnd:
                    replayDone = true
                    logger.notice("\(self.logPrefix, privacy: .public) live")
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
            }
        } catch {
            failure = error
        }
        guard !isClosed else { return }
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
