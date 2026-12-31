// RemoteDiscoveryHubTests.swift

@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

nonisolated final class FakeDiscoveryGateway: RemoteDiscoveryGatewaying, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [GatewayCall] = []
    private var connectedHandlers: [@Sendable () -> Void] = []
    private var discoveryObservers: [@Sendable (GatewayDiscoveryEvent) -> Void] = []

    var calls: [GatewayCall] { lock.withLock { recorded } }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        lock.withLock { recorded.append(call) }
        return .done
    }

    func observeConnected(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { connectedHandlers.append(handler) }
    }

    func observeDiscovery(_ observer: @escaping @Sendable (GatewayDiscoveryEvent) -> Void) {
        lock.withLock { discoveryObservers.append(observer) }
    }

    func connect() {
        lock.withLock { connectedHandlers }.forEach { $0() }
    }

    func push(_ event: GatewayDiscoveryEvent) {
        lock.withLock { discoveryObservers }.forEach { $0(event) }
    }
}

nonisolated struct RemoteDiscoveryHubTests {
    /// Iterates `stream` into a mailbox until cancelled.
    private func drain(_ stream: AsyncStream<GatewayDiscoveryEvent>) -> (Task<Void, Never>, AsyncMailbox<GatewayDiscoveryEvent>) {
        let box = AsyncMailbox<GatewayDiscoveryEvent>()
        let task = Task { for await event in stream { box.put(event) } }
        return (task, box)
    }

    @Test func everySubscribeSendsStartLastEndSendsStop() async {
        let gateway = FakeDiscoveryGateway()
        let hub = RemoteDiscoveryHub(gateway: gateway)
        let (first, _) = drain(hub.subscribe())
        let (second, _) = drain(hub.subscribe())
        await hub.pendingCall?.value
        #expect(gateway.calls == [.discoveryStart, .discoveryStart])
        first.cancel()
        await first.value
        await hub.pendingCall?.value
        #expect(gateway.calls == [.discoveryStart, .discoveryStart])
        #expect(hub.subscriberCount == 1)
        second.cancel()
        await second.value
        await hub.pendingCall?.value
        #expect(gateway.calls == [.discoveryStart, .discoveryStart, .discoveryStop])
        #expect(hub.subscriberCount == 0)
    }

    /// Try Again restarts the browse task; whichever of the old task's end and
    /// the new one's start comes first, the last call the gateway gets is a start.
    @Test(arguments: [true, false])
    func retryEndsWithStartInEitherOrder(newStartsFirst: Bool) async {
        let gateway = FakeDiscoveryGateway()
        let hub = RemoteDiscoveryHub(gateway: gateway)
        let (old, _) = drain(hub.subscribe())
        await hub.pendingCall?.value
        gateway.push(.failed(reason: "The browse ended."))
        var new: Task<Void, Never>?
        if newStartsFirst { new = drain(hub.subscribe()).0 }
        old.cancel()
        await old.value
        if !newStartsFirst { new = drain(hub.subscribe()).0 }
        await hub.pendingCall?.value
        #expect(gateway.calls.filter { $0 == .discoveryStart }.count == 2)
        #expect(gateway.calls.last == .discoveryStart)
        #expect(hub.subscriberCount == 1)
        new?.cancel()
    }

    @Test func eventsFanOutToEverySubscriber() async {
        let gateway = FakeDiscoveryGateway()
        let hub = RemoteDiscoveryHub(gateway: gateway)
        let (first, firstBox) = drain(hub.subscribe())
        let (second, secondBox) = drain(hub.subscribe())
        gateway.push(.lost(id: "bonjour:gordon.local."))
        #expect(await firstBox.next() == .lost(id: "bonjour:gordon.local."))
        #expect(await secondBox.next() == .lost(id: "bonjour:gordon.local."))
        first.cancel()
        second.cancel()
    }

    @Test func reconnectResendsStartWhileSubscribed() async {
        let gateway = FakeDiscoveryGateway()
        let hub = RemoteDiscoveryHub(gateway: gateway)
        let (task, _) = drain(hub.subscribe())
        await hub.pendingCall?.value
        gateway.connect()
        await hub.pendingCall?.value
        #expect(gateway.calls == [.discoveryStart, .discoveryStart])
        task.cancel()
    }

    @Test func reconnectWithNoSubscribersSendsNothing() async {
        let gateway = FakeDiscoveryGateway()
        let hub = RemoteDiscoveryHub(gateway: gateway)
        gateway.connect()
        #expect(hub.pendingCall == nil)
        #expect(gateway.calls.isEmpty)
    }
}
