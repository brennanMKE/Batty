// GatewayReconnectTestSupport.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Answers each `open` as the test last asked: a socket pair whose peer end
/// arrives in `peers`, a failure, or nothing until `releaseHeld()`.
nonisolated final class ScriptedGatewayOpener: GatewayChannelOpening, @unchecked Sendable {
    enum Mode { case connect, fail, hold }

    let peers = AsyncMailbox<Int32>()
    /// The number of each attempt, from 1.
    let attempts = AsyncMailbox<Int>()
    private let lock = NSLock()
    private var mode: Mode
    private var opens = 0
    private var held: [@Sendable (Int32?, String?) -> Void] = []

    init(_ mode: Mode = .connect) {
        self.mode = mode
    }

    var count: Int { lock.withLock { opens } }

    func set(_ mode: Mode) {
        lock.withLock { self.mode = mode }
    }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        let (mode, attempt) = lock.withLock { () -> (Mode, Int) in
            opens += 1
            if self.mode == .hold { held.append(completion) }
            return (self.mode, opens)
        }
        switch mode {
        case .connect: connect(completion)
        case .fail: completion(nil, "no gateway")
        case .hold: break
        }
        attempts.put(attempt)
    }

    /// Connects every held attempt.
    func releaseHeld() {
        let waiting = lock.withLock { () -> [@Sendable (Int32?, String?) -> Void] in
            defer { held.removeAll() }
            return held
        }
        waiting.forEach(connect)
    }

    private func connect(_ completion: @Sendable (Int32?, String?) -> Void) {
        let (peerFD, clientFD) = GatewaySocketPair.make()
        peers.put(peerFD)
        completion(clientFD, nil)
    }
}

/// A `GatewayClient` on a virtual clock whose helper the test plays, one
/// `RawGatewayPeer` per connection.
nonisolated struct ReconnectHarness {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static let ack = GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1,
                                     key: GatewayChannelFixtures.readyKey)

    let opener: ScriptedGatewayOpener
    let clock = TestClock()
    /// One attempt's time limit. Stands still unless a test moves it, and
    /// stays out of `clock`'s sleeper count.
    let attemptClock = TestClock()
    let client: GatewayClient
    let statuses = AsyncMailbox<GatewayClient.Status>()

    init(_ mode: ScriptedGatewayOpener.Mode = .connect) {
        opener = ScriptedGatewayOpener(mode)
        client = GatewayClient(opener: opener, clock: clock, attemptClock: attemptClock)
        client.observeStatus { [statuses] in statuses.put($0) }
    }

    /// Runs after everything already asked of the client.
    func settle() {
        client.queue.sync {}
    }

    /// Nothing is waiting to connect again. The clock alone can't say so: a
    /// retry registers its sleep only once its task runs.
    var hasNoRetry: Bool { !client.isRetryScheduled && clock.pendingCount == 0 }

    /// The next connection's peer, once it has read the `hello`.
    func greetedPeer() async throws -> RawGatewayPeer {
        guard let fd = await opener.peers.next() else { throw Failure(description: "no connection was made") }
        let peer = RawGatewayPeer(fd: fd)
        guard case .hello? = await peer.messages.next() else { throw Failure(description: "no hello") }
        return peer
    }

    /// The next connection's peer, after it answered the `hello`.
    func acceptedPeer() async throws -> RawGatewayPeer {
        let peer = try await greetedPeer()
        peer.send(.helloAck(Self.ack))
        return peer
    }

    /// Releases the waiting retry. False if none was waiting, or it wasn't
    /// due after `seconds`.
    func fireRetry(after seconds: Double) async -> Bool {
        guard await clock.waitForSleepers(1) else { return false }
        guard clock.pendingCount == 1 else { return false }
        return await clock.advance(by: .seconds(seconds)) == 1
    }

    /// Fails the first attempt, so the client is `.unavailable`.
    func makeUnavailable() async {
        opener.set(.fail)
        client.start()
        #expect(await becameUnavailable())
    }

    /// Skips to the next `.unavailable` this harness hasn't seen yet.
    func becameUnavailable() async -> Bool {
        await statuses.next { if case .unavailable = $0 { true } else { false } } != nil
    }

    /// Whether attempt `number` was made.
    func attempted(_ number: Int) async -> Bool {
        await opener.attempts.next { $0 == number } != nil
    }
}

nonisolated extension RawGatewayPeer {
    func nextDataOpen() async throws -> GatewayDataOpen {
        let message = await messages.next()
        guard case .dataOpen(let open)? = message else {
            throw ReconnectHarness.Failure(description: "expected dataOpen, got \(String(describing: message))")
        }
        return open
    }
}
