// HostSocketTransportTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

/// What a transport sends when its Tab closes around the start of its shell.
nonisolated struct HostSocketTransportTests {
    private let opener = SocketPairOpener()
    private let client: HostClient
    private let id = UUID()

    init() {
        client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        opener.helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242)))
        client.start()
    }

    private enum Sent: Equatable {
        case create(UUID)
        case attach(UUID)
        case close(UUID)
        case detach(UUID)
        case forget(UUID)
        case input(UUID, Data)
    }

    /// Everything about Terminal Sessions sent so far, up to a marker.
    private func sent() async throws -> [Sent] {
        client.send(.listSessions)
        var sent: [Sent] = []
        while let message = await opener.helper.next() {
            switch message {
            case .listSessions: return sent
            case .create(let create): sent.append(.create(create.sessionID))
            case .attach(let id, _): sent.append(.attach(id))
            case .close(let id): sent.append(.close(id))
            case .detach(let id): sent.append(.detach(id))
            case .forget(let id): sent.append(.forget(id))
            case .input(let id, let bytes): sent.append(.input(id, bytes))
            default: break
            }
        }
        Issue.record("the connection ended before the marker")
        throw CancellationError()
    }

    private func start(_ transport: HostSocketTransport) {
        let spec = HostSpawnSpecBuilder.build(HostClientTests.inputs, cols: 80, rows: 24)
        transport.start(sessionID: id, spec: spec, xpixel: 0, ypixel: 0) { _ in }
    }

    private func shellsLeft(_ messages: [Sent]) -> Int {
        var left: Set<UUID> = []
        for message in messages {
            switch message {
            case .create(let id), .attach(let id): left.insert(id)
            case .close(let id): left.remove(id)
            default: break
            }
        }
        return left.count
    }

    /// Each Tab gets its size on one thread while it closes on another.
    @Test(arguments: [HostTerminalBridge.Mode.start, .reattach])
    func aStartThatOverlapsACloseLeavesNoShell(mode: HostTerminalBridge.Mode) async throws {
        let client = client
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                DispatchQueue.concurrentPerform(iterations: 600) { _ in
                    var bridge: HostTerminalBridge? = HostTerminalBridge(tabID: UUID(), inputs: HostClientTests.inputs, transport: HostSocketTransport(client: client), mode: mode)
                    let group = DispatchGroup()
                    let gate = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async(group: group) { [bridge] in
                        gate.signal()
                        bridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
                    }
                    gate.wait()
                    bridge?.close()
                    bridge = nil
                    group.wait()
                }
                done.resume()
            }
        }
        let left = shellsLeft(try await sent())
        #expect(left == 0, "\(left) shells left")
    }

    /// The same without the bridge, whose own `closed` check keeps most
    /// closes out of the overlap: both calls set off together, again and again.
    @Test func aTransportClosedWhileItStartsLeavesNoShell() async throws {
        let client = client
        let spec = HostSpawnSpecBuilder.build(HostClientTests.inputs, cols: 80, rows: 24)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                for _ in 0..<2000 {
                    let transport = HostSocketTransport(client: client)
                    let id = UUID()
                    DispatchQueue.concurrentPerform(iterations: 2) { side in
                        if side == 1 {
                            transport.close()
                        } else {
                            transport.start(sessionID: id, spec: spec, xpixel: 0, ypixel: 0) { _ in }
                        }
                    }
                    // As the bridge's `deinit` does.
                    transport.close()
                }
                done.resume()
            }
        }
        let left = shellsLeft(try await sent())
        #expect(left == 0, "\(left) shells left")
    }

    @Test func aStartAfterCloseSendsNothing() async throws {
        let transport = HostSocketTransport(client: client)
        transport.close()
        start(transport)
        #expect(try await sent().isEmpty)
    }

    @Test func anAttachAfterCloseSendsNothing() async throws {
        let transport = HostSocketTransport(client: client, restoredSessionID: id)
        transport.close()
        transport.attach(sessionID: id) { _ in }
        transport.sendInput(Data("x".utf8))
        #expect(try await sent() == [.close(id)])
    }

    @Test func aStartAfterDetachSendsNothing() async throws {
        let transport = HostSocketTransport(client: client)
        transport.detach()
        start(transport)
        #expect(try await sent().isEmpty)
    }

    /// The quit leaves it running, also when the Tab goes away afterwards.
    @Test func aCloseAfterDetachSendsNothing() async throws {
        let transport = HostSocketTransport(client: client, restoredSessionID: id)
        transport.attach(sessionID: id) { _ in }
        transport.detach()
        transport.close()
        #expect(try await sent() == [.attach(id), .detach(id)])
    }

    /// The new shell of a Tab whose old one had exited while Batty was closed.
    @Test func aStartAfterForgetIsSent() async throws {
        let transport = HostSocketTransport(client: client, restoredSessionID: id)
        transport.attach(sessionID: id) { _ in }
        transport.forget()
        start(transport)
        transport.sendInput(Data("x".utf8))
        #expect(try await sent() == [.attach(id), .forget(id), .create(id), .input(id, Data("x".utf8))])
    }

    @Test func closingARestoredTabThatWasNeverShownSendsOneClose() async throws {
        let transport = HostSocketTransport(client: client, restoredSessionID: id)
        transport.close()
        transport.close()
        #expect(try await sent() == [.close(id)])
    }
}
