// GatewayChannelTests.swift

@testable import BattyKit
import BattyGatewayCore
import Darwin
import Foundation
import GatewayProtocol
import HostProtocol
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

nonisolated struct FailingGatewayOpener: GatewayChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no gateway")
    }
}

/// Plays one end of the channel with blocking reads on a background thread.
nonisolated final class RawGatewayPeer: @unchecked Sendable {
    let fd: Int32
    let messages = AsyncMailbox<GatewayMessage>()
    let closed = AsyncMailbox<Bool>()

    init(fd: Int32) {
        self.fd = fd
        Thread.detachNewThread { [self] in
            var decoder = GatewayFrameDecoder()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0, let frames = try? decoder.append(Data(buffer[0..<count])) else { break }
                for frame in frames {
                    if let message = try? GatewayMessage(frame: frame) { messages.put(message) }
                }
            }
            closed.put(true)
        }
    }

    func send(_ message: GatewayMessage) {
        let data = message.encoded()
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    func close() {
        shutdown(fd, SHUT_RDWR)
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
        Darwin.close(peerFD)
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
        Darwin.close(opener.peerFD)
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
        let client = GatewayClient(opener: opener, clock: clock, helloTimeout: .seconds(5))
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
        Darwin.close(opener.peerFD)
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
        Darwin.close(opener.peerFD)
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
