// GatewayChannelTests.swift

@testable import BattyKit
import BattyGatewayCore
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
import os
import Testing

nonisolated enum GatewaySocketPair {
    static func make() -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        SIGPIPESuppression.apply(to: fds[0])
        SIGPIPESuppression.apply(to: fds[1])
        return (fds[0], fds[1])
    }
}

/// Gives the client one end of a socket pair once; the other end goes to a
/// real `GatewayService` or a raw test peer.
nonisolated final class GatewaySocketPairOpener: GatewayChannelOpening, @unchecked Sendable {
    let peerFD: Int32
    private let clientFD: Int32
    private let once = HostOnce()

    init() {
        (peerFD, clientFD) = GatewaySocketPair.make()
    }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        once.claim() ? completion(clientFD, nil) : completion(nil, "already opened")
    }
}

/// A fresh socket pair on every `open`, for tests that reconnect; each peer
/// end arrives in `peers`.
nonisolated final class GatewayReopeningSocketPairOpener: GatewayChannelOpening, @unchecked Sendable {
    let peers = AsyncMailbox<Int32>()

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        let (peerFD, clientFD) = GatewaySocketPair.make()
        peers.put(peerFD)
        completion(clientFD, nil)
    }
}

nonisolated struct FailingGatewayOpener: GatewayChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no gateway")
    }
}

/// Plays one end of the channel with blocking reads on a background thread.
///
/// The peer owns `fd`: its reader thread closes it once its loop ends, so the
/// number stays allocated while the reader may still call `read`. Callers
/// never `Darwin.close` it; they call `close()` and may await `closed`. A
/// number closed by hand under a running reader can be reused by another
/// test's socket, and the stale reader then takes that socket's bytes.
nonisolated final class RawGatewayPeer: @unchecked Sendable {
    let fd: Int32
    let messages = AsyncMailbox<GatewayMessage>()
    let closed = AsyncMailbox<Bool>()
    private let lock = NSLock()
    private var released = false

    /// `beforeRead` runs on the reader thread before each `read`.
    init(fd: Int32, beforeRead: (@Sendable () -> Void)? = nil) {
        self.fd = fd
        Thread.detachNewThread { [self] in
            var decoder = GatewayFrameDecoder()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                beforeRead?()
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0, let frames = try? decoder.append(Data(buffer[0..<count])) else { break }
                for frame in frames {
                    if let message = try? GatewayMessage(frame: frame) { messages.put(message) }
                }
            }
            lock.withLock {
                released = true
                Darwin.close(fd)
            }
            closed.put(true)
        }
    }

    /// Holds the lock across a blocking `write`, which is fine for the small
    /// control frames tests send; a large send would hold off `close()`.
    func send(_ message: GatewayMessage) {
        let data = message.encoded()
        lock.withLock {
            guard !released else { return }
            _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
    }

    /// Ends the reader: a blocked `read` wakes and the next one returns 0.
    func close() {
        lock.withLock {
            guard !released else { return }
            shutdown(fd, SHUT_RDWR)
        }
    }
}

/// `RawGatewayPeer` keeps its descriptor number until its reader has stopped.
nonisolated struct RawGatewayPeerTests {
    @Test func closeKeepsTheDescriptorUntilItsReaderStops() async {
        let (a, b) = GatewaySocketPair.make()
        let gate = DispatchSemaphore(value: 0)
        // Parks the reader before its first `read`: between reads.
        let peer = RawGatewayPeer(fd: a, beforeRead: { gate.wait() })
        defer { gate.signal() }
        peer.close()
        #expect(fcntl(a, F_GETFD) != -1)
        gate.signal()
        #expect(await peer.closed.next() == true)
        #expect(peer.messages.buffered.isEmpty)
        Darwin.close(b)
    }

    @Test func sendAfterTheReaderStoppedWritesNothing() async {
        let (a, b) = GatewaySocketPair.make()
        let peer = RawGatewayPeer(fd: a)
        Darwin.close(b)
        #expect(await peer.closed.next() == true)
        // May reuse `a`'s number.
        let (c, d) = GatewaySocketPair.make()
        peer.send(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test")))
        for end in [c, d] {
            var byte: UInt8 = 0
            let count = recv(end, &byte, 1, MSG_DONTWAIT)
            let error = errno
            #expect(count == -1 && error == EAGAIN, "fd \(end) got \(count) bytes")
        }
        Darwin.close(c)
        Darwin.close(d)
    }
}

nonisolated extension GatewayService {
    /// A service with only a key status: calls fail with `keyUnavailable`.
    convenience init(pid: Int32 = getpid(), keyStatus: @escaping @Sendable () -> GatewayKeyStatus, onIdle: @escaping @Sendable () -> Void) {
        self.init(
            pid: pid,
            loadKey: { GatewayLoadedKey(status: keyStatus(), identity: nil) },
            openStore: { .failure(.storeUnreadable(reason: "no store in this test")) },
            onIdle: onIdle
        )
    }
}

nonisolated final class KeyLoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() -> Int { lock.withLock { value += 1; return value } }
}

nonisolated struct GatewayChannelTests {
    static let readyKey = GatewayKeyStatus.ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: "abc"))

    private func statuses(_ client: GatewayClient) -> AsyncMailbox<GatewayClient.Status> {
        let box = AsyncMailbox<GatewayClient.Status>()
        client.observeStatus { box.put($0) }
        return box
    }

    private func connectedAck(_ box: AsyncMailbox<GatewayClient.Status>) async -> GatewayHelloAck? {
        let status = await box.next { status in
            switch status {
            case .connected, .unavailable, .versionMismatch: true
            default: false
            }
        }
        if case .connected(let ack)? = status { return ack }
        return nil
    }

    @Test func helloReturnsKeyStatus() async {
        let opener = GatewaySocketPairOpener()
        let service = GatewayService(pid: 77, keyStatus: { Self.readyKey }, onIdle: {})
        service.addClient(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let box = statuses(client)
        client.start()
        let ack = await connectedAck(box)
        #expect(ack?.key == Self.readyKey)
        #expect(ack?.pid == 77)
        #expect(ack?.protocolVersion == GatewayProtocolVersion.current)
        client.stop()
    }

    @Test func helloReportsKeyLoadFailure() async {
        let opener = GatewaySocketPairOpener()
        let service = GatewayService(keyStatus: { .failed(reason: "can't read it") }, onIdle: {})
        service.addClient(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let box = statuses(client)
        client.start()
        #expect(await connectedAck(box)?.key == .failed(reason: "can't read it"))
        client.stop()
    }

    @Test func failedKeyIsRetriedOnTheNextHello() async {
        let calls = KeyLoadCounter()
        let service = GatewayService(keyStatus: {
            calls.increment() == 1 ? .failed(reason: "first") : Self.readyKey
        }, onIdle: {})
        for expected in [GatewayKeyStatus.failed(reason: "first"), Self.readyKey, Self.readyKey] {
            let opener = GatewaySocketPairOpener()
            service.addClient(fd: opener.peerFD)
            let client = GatewayClient(opener: opener, clock: TestClock())
            let box = statuses(client)
            client.start()
            #expect(await connectedAck(box)?.key == expected)
            client.stop()
        }
        // A ready key is cached: the third hello didn't load again.
        #expect(calls.count == 2)
    }

    @Test func protocolMismatchIsReported() async {
        let opener = GatewaySocketPairOpener()
        let service = GatewayService(keyStatus: { Self.readyKey }, onIdle: {})
        service.addClient(fd: opener.peerFD)
        let appVersion = GatewayProtocolVersion.current + 1
        let client = GatewayClient(opener: opener, clock: TestClock(), protocolVersion: appVersion)
        let box = statuses(client)
        client.start()
        let status = await box.next { if case .versionMismatch = $0 { true } else { false } }
        #expect(status == .versionMismatch(gateway: nil, app: appVersion))
    }

    @Test func firstFrameMustBeHello() async {
        let (serviceFD, peerFD) = GatewaySocketPair.make()
        let service = GatewayService(keyStatus: { Self.readyKey }, onIdle: {})
        service.addClient(fd: serviceFD)
        let peer = RawGatewayPeer(fd: peerFD)
        peer.send(.status(Self.readyKey))
        let reply = await peer.messages.next()
        guard case .error(let error)? = reply else {
            Issue.record("expected an error, got \(String(describing: reply))")
            return
        }
        #expect(error.code == .helloRequired)
        #expect(await peer.closed.next() == true)
    }

    @Test func gatewayClosingMarksUnavailable() async {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let box = statuses(client)
        client.start()
        guard case .hello? = await peer.messages.next() else {
            Issue.record("no hello")
            return
        }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: Self.readyKey)))
        _ = await box.next { if case .connected = $0 { true } else { false } }
        peer.close()
        let status = await box.next { if case .unavailable = $0 { true } else { false } }
        #expect(status != nil)
    }

    @Test func openerFailureMarksUnavailable() async {
        let client = GatewayClient(opener: FailingGatewayOpener(), clock: TestClock())
        let box = statuses(client)
        client.start()
        let status = await box.next { if case .unavailable = $0 { true } else { false } }
        #expect(status == .unavailable("no gateway"))
    }

    @Test func helloTimeoutMarksUnavailable() async {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let clock = TestClock()
        let client = GatewayClient(opener: opener, clock: TestClock(), attemptClock: clock, helloTimeout: .seconds(5))
        let box = statuses(client)
        client.start()
        guard case .hello? = await peer.messages.next() else {
            Issue.record("no hello")
            return
        }
        #expect(await clock.waitForSleepers(1))
        _ = await clock.advance(by: .seconds(5))
        let status = await box.next { if case .unavailable = $0 { true } else { false } }
        #expect(status == .unavailable("The Remote Terminals helper didn't answer."))
        #expect(await peer.closed.next() == true)
    }

    /// A client whose helper takes the open and never replies (#1110).
    private func silentClient() -> (ScriptedGatewayOpener, TestClock, GatewayClient) {
        let opener = ScriptedGatewayOpener(.hold)
        let attemptClock = TestClock()
        return (opener, attemptClock, GatewayClient(opener: opener, clock: TestClock(), attemptClock: attemptClock, helloTimeout: .seconds(5)))
    }

    @Test func aHelperThatNeverAnswersTheOpenIsUnavailable() async {
        let (opener, attemptClock, client) = silentClient()
        let box = statuses(client)
        client.start()
        #expect(await opener.attempts.next() == 1)
        #expect(await attemptClock.waitForSleepers(1))
        #expect(await attemptClock.advance(by: .seconds(5)) == 1)
        #expect(await box.next { if case .unavailable = $0 { true } else { false } } == .unavailable("The Remote Terminals helper didn't answer."))
    }

    @Test func everyWaiterIsAnsweredWhenTheOpenTimesOut() async {
        let (opener, attemptClock, client) = silentClient()
        let answers = AsyncMailbox<GatewayClient.Status>()
        for _ in 0..<3 { Task { answers.put(await client.awaitConnected()) } }
        // Every attempt times out: a waiter that asks late starts another.
        let driver = Task {
            while !Task.isCancelled, await attemptClock.waitForSleepers(1) {
                await attemptClock.advance(by: .seconds(5))
            }
        }
        for _ in 0..<3 {
            #expect(await answers.next() == .unavailable("The Remote Terminals helper didn't answer."))
        }
        driver.cancel()
        withExtendedLifetime(opener) {}
    }

    @Test func aLateGatewaySocketIsClosed() async {
        let (opener, attemptClock, client) = silentClient()
        let box = statuses(client)
        client.start()
        #expect(await opener.attempts.next() == 1)
        #expect(await attemptClock.waitForSleepers(1))
        await attemptClock.advance(by: .seconds(5))
        #expect(await box.next { if case .unavailable = $0 { true } else { false } } != nil)
        opener.releaseHeld()
        guard let fd = await opener.peers.next() else { return }
        let peer = RawGatewayPeer(fd: fd)
        #expect(await peer.closed.next() == true)
        #expect(peer.messages.buffered.isEmpty)
        withExtendedLifetime(client) {}
    }

    @Test func sleepDoesNotUseUpTheGatewayLimit() async {
        let (opener, attemptClock, client) = silentClient()
        let box = statuses(client)
        client.start()
        #expect(await opener.attempts.next() == 1)
        #expect(await attemptClock.waitForSleepers(1))
        #expect(await attemptClock.sleepMac(for: .seconds(3600)) == 1)
        #expect(await attemptClock.waitForSleepers(1))
        client.queue.sync {}
        #expect(!box.buffered.contains { if case .unavailable = $0 { true } else { false } })
        #expect(await attemptClock.advance(by: .seconds(5)) == 1)
        #expect(await box.next { if case .unavailable = $0 { true } else { false } } != nil)
    }

    @Test func stopDisablesAndClosesTheSocket() async {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let box = statuses(client)
        client.start()
        _ = await peer.messages.next()
        _ = await box.next { $0 == .connecting }
        client.stop()
        let status = await box.next { $0 == .disabled }
        #expect(status == .disabled)
        #expect(await peer.closed.next() == true)
    }

    @Test func observeConnectedFiresOncePerConnection() async {
        let opener = GatewayReopeningSocketPairOpener()
        let client = GatewayClient(opener: opener, clock: TestClock())
        let connections = AsyncMailbox<Bool>()
        client.observeConnected { connections.put(true) }
        let box = statuses(client)
        let ack = GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: Self.readyKey)

        client.start()
        guard let firstFD = await opener.peers.next() else {
            Issue.record("no first open")
            return
        }
        let first = RawGatewayPeer(fd: firstFD)
        guard case .hello? = await first.messages.next() else {
            Issue.record("no first hello")
            return
        }
        first.send(.helloAck(ack))
        #expect(await connections.next() == true)
        // A key update re-sets `.connected` on the same connection.
        first.send(.status(.failed(reason: "changed")))
        first.close()
        _ = await box.next { if case .unavailable = $0 { true } else { false } }
        #expect(connections.buffered.isEmpty)

        client.start()
        guard let secondFD = await opener.peers.next() else {
            Issue.record("no second open")
            return
        }
        let second = RawGatewayPeer(fd: secondFD)
        guard case .hello? = await second.messages.next() else {
            Issue.record("no second hello")
            return
        }
        second.send(.helloAck(ack))
        #expect(await connections.next() == true)
        client.stop()
        #expect(await second.closed.next() == true)
        #expect(connections.buffered.isEmpty)
    }

    @Test func lastClientClosingCallsOnIdle() async {
        let idle = AsyncMailbox<Bool>()
        let service = GatewayService(keyStatus: { Self.readyKey }, onIdle: { idle.put(true) })
        let opener = GatewaySocketPairOpener()
        service.addClient(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let box = statuses(client)
        client.start()
        _ = await connectedAck(box)
        client.stop()
        #expect(await idle.next() == true)
    }
}

/// Calls and streams on the app's side of the channel, against a raw peer.
nonisolated struct GatewayChannelStreamTests {
    private struct Connected {
        let client: GatewayClient
        let peer: RawGatewayPeer
        let opener: GatewaySocketPairOpener
    }

    private func connect() async throws -> Connected {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        client.start()
        guard case .hello? = await peer.messages.next() else { throw CancellationError() }
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        guard case .connected = await client.awaitConnected() else { throw CancellationError() }
        return Connected(client: client, peer: peer, opener: opener)
    }

    @Test func cancellingAWaitingCallFailsIt() async throws {
        let connected = try await connect()
        let client = connected.client
        let waiting = Task { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.servers)) } catch { return .failure(error) }
        }
        guard case .request? = await connected.peer.messages.next() else {
            Issue.record("no request")
            return
        }
        waiting.cancel()
        #expect(await waiting.value == .failure(.gatewayUnavailable(reason: "cancelled")))
        #expect(await client.pendingCallCount() == 0)
        client.stop()
        connected.peer.close()
    }

    /// The last word counts: from the server's own answer or from what the
    /// helper keeps, also once an older server took its place.
    @Test func whatAServerOffersFollowsTheLastAnswer() async throws {
        let connected = try await connect()
        let client = connected.client
        let info = { (offered: [String]?) in ServerInfo(name: "mini", serverVersion: "t", keyHash: "aa11", capabilities: offered) }
        func answered(_ call: GatewayCall, _ reply: GatewayReply) async throws -> Bool {
            let waiting = Task { try? await client.call(call) }
            guard case .request(let request)? = await connected.peer.messages.next() else {
                Issue.record("no request")
                return false
            }
            connected.peer.send(.response(GatewayResponse(id: request.id, result: .success(reply))))
            #expect(await waiting.value == reply)
            return client.offers("modes", pin: "aa11")
        }
        func stored(_ offered: [String]?) -> GatewayReply {
            .servers([GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Date(timeIntervalSince1970: 0), lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil,
                                          details: GatewayServerDetails(serverVersion: "t", platform: nil, capabilities: offered, learnedAt: Date(timeIntervalSince1970: 0)))])
        }
        let ask = GatewayCall.info(GatewayServerTarget(pin: "aa11"))
        #expect(!client.offers("modes", pin: "aa11"))
        #expect(try await answered(.servers, stored(["modes"])))
        #expect(!client.offers("modes", pin: "bb22"))
        #expect(try await !answered(.servers, stored(nil)), "one from before capabilities")
        #expect(try await answered(ask, .info(info(["modes", "other"]))))
        #expect(try await !answered(ask, .info(info(["other"]))))
        #expect(try await answered(.servers, stored(["modes"])))
        #expect(try await !answered(ask, .info(info(nil))))
        client.stop()
        connected.peer.close()
    }

    /// A full list replaces what was known, one with labels only what it names.
    @Test func whichProgramsAServerNamesFollowsItsLists() async throws {
        let connected = try await connect()
        let client = connected.client
        let target = GatewayServerTarget(pin: "aa11")
        func terminal(_ id: String, _ program: String?) -> TerminalInfo {
            TerminalInfo(id: id, title: "", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, executable: program)
        }
        func answered(_ call: GatewayCall, _ reply: GatewayReply) async throws -> [String] {
            let waiting = Task { try? await client.call(call) }
            guard case .request(let request)? = await connected.peer.messages.next() else { throw CancellationError() }
            connected.peer.send(.response(GatewayResponse(id: request.id, result: .success(reply))))
            #expect(await waiting.value == reply)
            #expect(!client.namesProgram(terminalID: "t1", pin: "bb22"))
            return ["t1", "t2", "t3"].filter { client.namesProgram(terminalID: $0, pin: "aa11") }
        }
        let (all, some) = (GatewayCall.terminals(target, labels: [:]), GatewayCall.terminals(target, labels: ["a": "b"]))
        #expect(try await answered(all, .terminals([terminal("t1", "/bin/zsh"), terminal("t2", nil)])) == ["t1"])
        #expect(try await answered(some, .terminals([terminal("t3", "/bin/zsh")])) == ["t1", "t3"])
        #expect(try await answered(some, .terminals([terminal("t3", nil)])) == ["t1"])
        #expect(try await answered(.create(target, CreateTerminalRequest()), .created(terminal("t2", "/bin/zsh"), usage: nil)) == ["t1", "t2"])
        #expect(try await answered(all, .terminals([terminal("t2", "/bin/zsh")])) == ["t2"])
        client.stop()
        connected.peer.close()
    }

    @Test func finishedCallLeavesNoCancellationState() async throws {
        let connected = try await connect()
        let client = connected.client
        let waiting = Task { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) { return .success(try await client.call(.servers)) } catch { return .failure(error) }
        }
        guard case .request(let request)? = await connected.peer.messages.next() else {
            Issue.record("no request")
            return
        }
        connected.peer.send(.response(GatewayResponse(id: request.id, result: .success(.servers([])))))
        #expect(await waiting.value == .success(.servers([])))
        // Cancelling a finished call leaves nothing behind.
        waiting.cancel()
        #expect(await client.pendingCallCount() == 0)
        client.stop()
        connected.peer.close()
    }

    @Test func gatewayClosingEndsOpenStreams() async throws {
        let connected = try await connect()
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = connected.client.openStream(target: GatewayServerTarget(pin: "aa"), terminalID: "t1", role: .observer) { events.put($0) }
        guard case .streamOpen(let open)? = await connected.peer.messages.next() else {
            Issue.record("no streamOpen; events: \(events.buffered)")
            return
        }
        #expect(open.role == .observer)
        connected.peer.close()
        guard case .ended(.failed(.gatewayUnavailable), _)? = await events.next() else {
            Issue.record("expected the stream to end")
            return
        }
    }

    @Test func unknownStreamFrameKindIsSkipped() async throws {
        let connected = try await connect()
        let events = AsyncMailbox<GatewayStreamEvent>()
        _ = connected.client.openStream(target: GatewayServerTarget(pin: "aa"), terminalID: "t1", role: .controller) { events.put($0) }
        guard case .streamOpen(let open)? = await connected.peer.messages.next() else {
            Issue.record("no streamOpen")
            return
        }
        connected.peer.send(.streamData(streamID: open.streamID, frame: StreamFrame.output(Data("a".utf8)).encoded()))
        connected.peer.send(.streamData(streamID: open.streamID, frame: Data([99, 1, 2])))
        connected.peer.send(.streamData(streamID: open.streamID, frame: StreamFrame.output(Data("b".utf8)).encoded()))
        #expect(await events.next() == .frame(.output(Data("a".utf8))))
        #expect(await events.next() == .frame(.output(Data("b".utf8))))
        connected.client.stop()
        connected.peer.close()
    }

    @Test func streamCloseSendsCloseAndNoEnded() async throws {
        let connected = try await connect()
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = connected.client.openStream(target: GatewayServerTarget(pin: "aa"), terminalID: "t1", role: .controller) { events.put($0) }
        guard case .streamOpen(let open)? = await connected.peer.messages.next() else {
            Issue.record("no streamOpen")
            return
        }
        handle.close()
        #expect(await connected.peer.messages.next() == .streamClose(GatewayStreamClose(streamID: open.streamID)))
        connected.peer.send(.streamEnded(GatewayStreamEnded(streamID: open.streamID, reason: .finished)))
        #expect(await connected.client.pendingCallCount() == 0)
        #expect(events.buffered.isEmpty)
        connected.client.stop()
        connected.peer.close()
    }

    /// The peer never reads: the client's queue must stay free.
    @Test func largeWritesDoNotBlockTheClientQueue() async throws {
        let opener = GatewaySocketPairOpener()
        let client = GatewayClient(opener: opener, clock: TestClock())
        let ack = GatewayMessage.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)).encoded()
        _ = ack.withUnsafeBytes { Darwin.write(opener.peerFD, $0.baseAddress, $0.count) }
        guard case .connected = await client.awaitConnected() else {
            Issue.record("not connected")
            return
        }
        let handle = client.openStream(target: GatewayServerTarget(pin: "aa"), terminalID: "t1", role: .controller) { _ in }
        for _ in 0..<32 { handle.send(.input(Data(repeating: 0x61, count: 128 * 1024))) }
        #expect(await client.pendingCallCount() == 0)
        client.stop()
        Darwin.close(opener.peerFD)
    }
}

/// The gateway asking the app for a bound server's token over the channel.
nonisolated struct GatewayTokenChannelTests {
    static let account = AccountRequirements(issuer: "https://id.example.test", audience: "belfry-test", recentSignInSeconds: 600)
    static let token = GatewayBearerToken(value: "signed.jwt.value", expiresAt: Date().addingTimeInterval(3600), authTime: Date())

    /// A raw peer that greeted a real service, with or without offering tokens.
    private func greeted(providesTokens: Bool, tokenAskClock: TestClock = TestClock()) async throws -> (GatewayService, RawGatewayPeer) {
        let opener = GatewaySocketPairOpener()
        let service = GatewayService(
            loadKey: { GatewayLoadedKey(status: GatewayChannelTests.readyKey, identity: nil) },
            openStore: { .failure(.storeUnreadable(reason: "no store in this test")) },
            tokenAskClock: tokenAskClock,
            onIdle: {}
        )
        service.addClient(fd: opener.peerFD)
        let peer = RawGatewayPeer(fd: try openedClientFD(opener))
        peer.send(.hello(GatewayHello(protocolVersion: GatewayProtocolVersion.current, clientKind: "test", providesTokens: providesTokens)))
        guard case .helloAck? = await peer.messages.next() else { throw CancellationError() }
        return (service, peer)
    }

    private func openedClientFD(_ opener: GatewaySocketPairOpener) throws -> Int32 {
        let box = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        opener.open { fd, _ in box.withLock { $0 = fd } }
        guard let fd = box.withLock({ $0 }) else { throw CancellationError() }
        return fd
    }

    @Test func tokenRequestReachesProvidingClient() async throws {
        let (service, peer) = try await greeted(providesTokens: true)
        let asked = Task { try await service.tokenBroker.token(account: Self.account, serverName: "mini", need: .recentSignIn(maxAge: 60)) }
        guard case .tokenRequest(let request)? = await peer.messages.next() else {
            Issue.record("no token request")
            peer.close()
            return
        }
        #expect(request.account == Self.account)
        #expect(request.serverName == "mini")
        #expect(request.need == .recentSignIn(maxAge: 60))
        peer.send(.tokenResponse(GatewayTokenResponse(id: request.id, result: .token(Self.token))))
        #expect(try await asked.value == "signed.jwt.value")
        peer.close()
    }

    @Test func tokenResponseResolvesAsk() async throws {
        let (service, peer) = try await greeted(providesTokens: true)
        let asked = Task { () -> GatewaySignInError? in
            do {
                _ = try await service.tokenBroker.token(account: Self.account, serverName: nil, need: .signedIn)
                return nil
            } catch {
                return error as? GatewaySignInError
            }
        }
        guard case .tokenRequest(let request)? = await peer.messages.next() else {
            Issue.record("no token request")
            peer.close()
            return
        }
        // An answer to another id is ignored; the right one resolves the ask.
        peer.send(.tokenResponse(GatewayTokenResponse(id: request.id + 100, result: .token(Self.token))))
        peer.send(.tokenResponse(GatewayTokenResponse(id: request.id, result: .signInRequired(recent: false))))
        #expect(await asked.value == .signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: false, appUnavailable: false)))
        peer.close()
    }

    @Test func closingChannelFailsPendingAsk() async throws {
        let (service, peer) = try await greeted(providesTokens: true)
        let asked = Task { () -> GatewaySignInError? in
            do {
                _ = try await service.tokenBroker.token(account: Self.account, serverName: nil, need: .signedIn)
                return nil
            } catch {
                return error as? GatewaySignInError
            }
        }
        guard case .tokenRequest? = await peer.messages.next() else {
            Issue.record("no token request")
            peer.close()
            return
        }
        peer.close()
        #expect(await asked.value?.needed.appUnavailable == true)
    }

    /// A providing app that never answers: after 30 s on the ask's clock the ask fails as
    /// `appUnavailable`, the broker's shared ask is gone (the next request asks again), and a
    /// late answer is ignored.
    @Test func unansweredTokenAskFailsAfterItsBound() async throws {
        let clock = TestClock()
        let (service, peer) = try await greeted(providesTokens: true, tokenAskClock: clock)
        let outcomes = AsyncMailbox<Result<String, GatewaySignInError>>()
        let ask = { @Sendable in
            _ = Task {
                do {
                    outcomes.put(.success(try await service.tokenBroker.token(account: Self.account, serverName: nil, need: .signedIn)))
                } catch {
                    outcomes.put(.failure(error as? GatewaySignInError ?? .signInRequired(GatewaySignInNeeded(account: Self.account, serverName: "unexpected", recent: false, appUnavailable: false))))
                }
            }
        }
        ask()
        guard case .tokenRequest(let unanswered)? = await peer.messages.next() else {
            Issue.record("no token request")
            peer.close()
            return
        }
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(29)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        #expect(await outcomes.next() == .failure(.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: false, appUnavailable: true, accountUnreachable: true))))

        peer.send(.tokenResponse(GatewayTokenResponse(id: unanswered.id, result: .token(Self.token))))
        ask()
        guard case .tokenRequest(let asked)? = await peer.messages.next() else {
            Issue.record("the broker didn't ask again after the bound")
            peer.close()
            return
        }
        #expect(asked.id != unanswered.id)
        peer.send(.tokenResponse(GatewayTokenResponse(id: asked.id, result: .token(Self.token))))
        #expect(await outcomes.next() == .success(Self.token.value))
        #expect(clock.pendingCount == 0)
        peer.close()
    }

    @Test func clientWithoutProvidesTokensIsNeverAsked() async throws {
        let (service, peer) = try await greeted(providesTokens: false)
        await #expect(throws: GatewaySignInError.signInRequired(GatewaySignInNeeded(account: Self.account, serverName: nil, recent: false, appUnavailable: true))) {
            try await service.tokenBroker.token(account: Self.account, serverName: nil, need: .signedIn)
        }
        // The next frame the peer sees is the answer to its own call, not a token request.
        peer.send(.request(GatewayRequest(id: 1, call: .servers)))
        guard case .response? = await peer.messages.next() else {
            Issue.record("expected the call's response first")
            peer.close()
            return
        }
        peer.close()
    }

    @Test func appClientSaysItProvidesTokensAndAnswers() async throws {
        let opener = GatewaySocketPairOpener()
        let peer = RawGatewayPeer(fd: opener.peerFD)
        let client = GatewayClient(opener: opener, clock: TestClock())
        let token = Self.token
        client.answerTokenRequests { request in
            request.need.isRecent ? .signInRequired(recent: true) : .token(token)
        }
        client.start()
        guard case .hello(let hello)? = await peer.messages.next() else { throw CancellationError() }
        #expect(hello.providesTokens)
        peer.send(.helloAck(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        guard case .connected = await client.awaitConnected() else { throw CancellationError() }
        peer.send(.tokenRequest(GatewayTokenRequest(id: 5, account: Self.account, serverName: nil, need: .signedIn)))
        #expect(await peer.messages.next() == .tokenResponse(GatewayTokenResponse(id: 5, result: .token(token))))
        peer.send(.tokenRequest(GatewayTokenRequest(id: 6, account: Self.account, serverName: nil, need: .recentSignIn(maxAge: nil))))
        #expect(await peer.messages.next() == .tokenResponse(GatewayTokenResponse(id: 6, result: .signInRequired(recent: true))))
        client.stop()
        peer.close()
    }
}
