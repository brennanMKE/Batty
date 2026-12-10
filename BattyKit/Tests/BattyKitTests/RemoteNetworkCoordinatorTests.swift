// RemoteNetworkCoordinatorTests.swift

@testable import BattyKit
import Foundation
import Testing

/// A scripted network: records starts and stops, and emits what a test says.
nonisolated final class FakeRemoteNetworkEvents: RemoteNetworkEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RemoteNetworkEvent) -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0

    var isRunning: Bool { lock.withLock { handler != nil } }

    func start(_ handler: @escaping @Sendable (RemoteNetworkEvent) -> Void) {
        lock.withLock {
            starts += 1
            self.handler = handler
        }
    }

    func stop() {
        lock.withLock {
            stops += 1
            handler = nil
        }
    }

    func emit(_ event: RemoteNetworkEvent) {
        lock.withLock { handler }?(event)
    }
}

nonisolated final class RecordingNetworkFollower: RemoteNetworkFollower, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case unavailable
        case available(RemoteNetworkTrigger)
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    func networkUnavailable() { lock.withLock { recorded.append(.unavailable) } }
    func networkAvailable(trigger: RemoteNetworkTrigger) { lock.withLock { recorded.append(.available(trigger)) } }
}

nonisolated final class RecordingGatewayNotifier: RemoteNetworkGatewayNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var sent: [Bool] { lock.withLock { recorded } }

    func networkChanged(online: Bool) async { lock.withLock { recorded.append(online) } }
}

nonisolated struct RemoteNetworkCoordinatorTests {
    static let wifi = RemoteNetworkPath(satisfied: true, signature: "en0:wifi")
    static let wifiAndTailnet = RemoteNetworkPath(satisfied: true, signature: "en0:wifi,utun4:other")
    static let none = RemoteNetworkPath(satisfied: false, signature: "")

    final class Harness: @unchecked Sendable {
        let source = FakeRemoteNetworkEvents()
        let clock = TestClock()
        let gateway = RecordingGatewayNotifier()
        let follower = RecordingNetworkFollower()
        let coordinator: RemoteNetworkCoordinator

        init(register: Bool = true) {
            coordinator = RemoteNetworkCoordinator(source: source, gateway: gateway, clock: clock)
            if register {
                coordinator.register(follower)
                source.emit(.path(RemoteNetworkCoordinatorTests.wifi))
            }
        }

        /// Advances past the settle window and waits for its report.
        func settle() async {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: RemoteNetworkCoordinator.settle) == 1)
            await coordinator.pendingSettle?.value
        }
    }

    @Test func sourceStartsWithTheFirstFollowerAndStopsWithTheLast() {
        let harness = Harness(register: false)
        let second = RecordingNetworkFollower()
        harness.coordinator.register(harness.follower)
        harness.coordinator.register(second)
        #expect(harness.source.starts == 1)
        harness.coordinator.unregister(harness.follower)
        #expect(harness.source.stops == 0)
        harness.coordinator.unregister(second)
        #expect(harness.source.stops == 1)
        #expect(!harness.coordinator.isRunning)
    }

    @Test func noFollowersMeansTheSourceNeverStarts() {
        let harness = Harness(register: false)
        harness.coordinator.handle(.willSleep)
        #expect(harness.source.starts == 0)
        #expect(!harness.source.isRunning)
        #expect(harness.gateway.sent.isEmpty)
    }

    @Test func offlinePathTellsFollowersAtOnce() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        #expect(harness.follower.calls == [.unavailable])
        #expect(!harness.coordinator.isOnline)
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false])
    }

    @Test func willSleepTellsFollowersAtOnce() {
        let harness = Harness()
        harness.source.emit(.willSleep)
        #expect(harness.follower.calls == [.unavailable])
    }

    @Test func onlinePathFiresOnceAfterTheSettleWindow() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        harness.source.emit(.path(Self.wifi))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .milliseconds(1900)) == 0)
        #expect(harness.follower.calls == [.unavailable])
        #expect(await harness.clock.advance(by: .milliseconds(100)) == 1)
        await harness.coordinator.pendingSettle?.value
        #expect(harness.follower.calls == [.unavailable, .available(.network)])
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false, true])
    }

    @Test func burstOfPathChangesFiresOnce() async {
        let harness = Harness()
        harness.source.emit(.path(Self.wifiAndTailnet))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 0)
        harness.source.emit(.path(Self.wifi))
        harness.source.emit(.path(Self.wifiAndTailnet))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 0)
        #expect(harness.follower.calls.isEmpty)
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        await harness.coordinator.pendingSettle?.value
        #expect(harness.follower.calls == [.available(.network)])
    }

    @Test func identicalPathUpdateWhileOnlineIsIgnored() {
        let harness = Harness()
        harness.source.emit(.path(Self.wifi))
        harness.source.emit(.path(Self.wifi))
        #expect(harness.coordinator.pendingSettle == nil)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.follower.calls.isEmpty)
    }

    @Test func wakeWithoutAPathWaitsForThePath() async {
        let harness = Harness()
        harness.source.emit(.willSleep)
        harness.source.emit(.path(Self.none))
        harness.source.emit(.didWake)
        #expect(harness.coordinator.pendingSettle == nil)
        harness.source.emit(.path(Self.wifi))
        await harness.settle()
        #expect(harness.follower.calls == [.unavailable, .available(.network)])
    }

    @Test func wakeWithASatisfiedPathFiresAfterTheSettleWindow() async {
        let harness = Harness()
        harness.source.emit(.willSleep)
        harness.source.emit(.didWake)
        await harness.settle()
        #expect(harness.follower.calls == [.unavailable, .available(.wake)])
        #expect(harness.coordinator.isOnline)
    }

    @Test func gatewayHearsEachTransitionInOrder() async {
        let harness = Harness()
        harness.source.emit(.willSleep)
        harness.source.emit(.path(Self.none))
        harness.source.emit(.didWake)
        harness.source.emit(.path(Self.wifi))
        await harness.settle()
        await harness.coordinator.pendingGatewayNotice?.value
        // Going offline twice says so once.
        #expect(harness.gateway.sent == [false, true])
    }

    @Test func eventsAfterTheLastFollowerLeavesAreDropped() {
        let harness = Harness()
        let handler = harness.source
        harness.coordinator.unregister(harness.follower)
        handler.emit(.willSleep)
        harness.coordinator.handle(.willSleep)
        #expect(harness.follower.calls.isEmpty)
    }
}
