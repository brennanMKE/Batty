// RemoteNetworkCoordinatorTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import Testing

/// A scripted network: records starts and stops, and emits what a test says.
/// Each hook runs once, with no lock held. `beforeStart`/`beforeStop` run as
/// the call begins, before it takes effect: a test re-enters the coordinator
/// there to stand in for another thread landing between the coordinator's
/// decision and its source call. `afterStart` runs once the handler is set,
/// to deliver an event synchronously from `start`.
nonisolated final class FakeRemoteNetworkEvents: RemoteNetworkEventSource, @unchecked Sendable {
    enum Op: Equatable, Sendable {
        case start
        case stop
    }

    private let lock = NSLock()
    private var handler: (@Sendable (RemoteNetworkEvent) -> Void)?
    private var recordedOps: [Op] = []
    private var hooks: [Hook: @Sendable () -> Void] = [:]
    private(set) var starts = 0
    private(set) var stops = 0

    var isRunning: Bool { lock.withLock { handler != nil } }
    var ops: [Op] { lock.withLock { recordedOps } }
    private var latestHandler: (@Sendable (RemoteNetworkEvent) -> Void)?
    /// The handler of the latest `start`, kept after a stop.
    var lastHandler: (@Sendable (RemoteNetworkEvent) -> Void)? { lock.withLock { latestHandler } }

    enum Hook: Hashable, Sendable {
        case beforeStart
        case afterStart
        case beforeStop
    }

    func on(_ hook: Hook, _ body: @escaping @Sendable () -> Void) {
        lock.withLock { hooks[hook] = body }
    }

    private func runHook(_ hook: Hook) {
        lock.withLock { hooks.removeValue(forKey: hook) }?()
    }

    func start(_ handler: @escaping @Sendable (RemoteNetworkEvent) -> Void) {
        runHook(.beforeStart)
        lock.withLock {
            starts += 1
            recordedOps.append(.start)
            self.handler = handler
            latestHandler = handler
        }
        runHook(.afterStart)
    }

    func stop() {
        runHook(.beforeStop)
        lock.withLock {
            stops += 1
            recordedOps.append(.stop)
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
        case gatewayConnected
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    func networkUnavailable() { lock.withLock { recorded.append(.unavailable) } }
    func networkAvailable(trigger: RemoteNetworkTrigger) { lock.withLock { recorded.append(.available(trigger)) } }
    func gatewayConnected() { lock.withLock { recorded.append(.gatewayConnected) } }
}

/// `dropNext` loses the next notice, as `call` does while the helper isn't
/// connected: it shows in `attempted` but not in `sent`.
nonisolated final class RecordingGatewayNotifier: RemoteNetworkGatewayNotifying, @unchecked Sendable {
    enum Event: Equatable {
        case refresh
        case online(Bool)
    }

    private let lock = NSLock()
    private var log: [Event] = []
    var events: [Event] { lock.withLock { log } }
    private var recorded: [Bool] = []
    private var attempts: [Bool] = []
    private var drop = false
    private var connected: (@Sendable () -> Void)?
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?
    var sent: [Bool] { lock.withLock { recorded } }
    var attempted: [Bool] { lock.withLock { attempts } }

    var dropNext: Bool {
        get { lock.withLock { drop } }
        set { lock.withLock { drop = newValue } }
    }

    /// The next call records its attempt, then waits for `releaseHeld()`: a
    /// slow sink.
    func holdNext() {
        lock.withLock { hold = true }
    }

    /// Returns once a held call is waiting.
    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if held != nil { return true }
                heldWaiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func releaseHeld() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { held = nil }
            return held
        }?.resume()
    }

    /// While set, each refresh waits for its cancellation, as a hung `tailscale` does.
    var refreshHangs: Bool {
        get { lock.withLock { hangs } }
        set { lock.withLock { hangs = newValue } }
    }
    private var hangs = false
    let sentNotices = AsyncMailbox<Bool>()
    let startedRefreshes = AsyncMailbox<Bool>()
    let endedRefreshes = AsyncMailbox<Bool>()

    func refreshTailnetAddresses() async {
        let hang = lock.withLock { () -> Bool in
            log.append(.refresh)
            return hangs
        }
        startedRefreshes.put(true)
        guard hang else { return }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        withExtendedLifetime(continuation) {}
        endedRefreshes.put(true)
    }

    func networkChanged(online: Bool) async {
        let wait = lock.withLock { () -> Bool in
            attempts.append(online)
            log.append(.online(online))
            guard hold else { return false }
            hold = false
            return true
        }
        if wait {
            await withCheckedContinuation { continuation in
                let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    held = continuation
                    defer { heldWaiter = nil }
                    return heldWaiter
                }
                waiter?.resume()
            }
        }
        lock.withLock {
            if drop {
                drop = false
            } else {
                recorded.append(online)
                sentNotices.put(online)
            }
        }
    }

    func observeConnected(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { connected = handler }
    }

    func simulateConnected() {
        lock.withLock { connected }?()
    }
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

    @Test func followersHearThatTheHelperConnected() {
        let harness = Harness()
        harness.gateway.simulateConnected()
        #expect(harness.follower.calls == [.gatewayConnected])
        harness.coordinator.unregister(harness.follower)
        harness.gateway.simulateConnected()
        #expect(harness.follower.calls == [.gatewayConnected])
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

    @Test func onlineNoticeGoesOutBeforeTheTailnetIsRead() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        harness.source.emit(.path(Self.wifi))
        await harness.settle()
        await harness.coordinator.pendingTailnetRefresh?.value
        #expect(harness.gateway.events == [.online(false), .online(true), .refresh])
    }

    @Test func aHangingTailscaleDoesNotHoldUpAnyNotice() async {
        let harness = Harness()
        harness.gateway.refreshHangs = true
        for _ in 0..<2 {
            harness.source.emit(.willSleep)
            #expect(await harness.gateway.sentNotices.next() == false)
            harness.source.emit(.didWake)
            await harness.settle()
            #expect(await harness.gateway.sentNotices.next() == true)
            #expect(await harness.gateway.startedRefreshes.next() != nil)
        }
        // The first sleep ended the first look; this one ends the second.
        #expect(await harness.gateway.endedRefreshes.next() != nil)
        harness.source.emit(.willSleep)
        #expect(await harness.gateway.endedRefreshes.next() != nil)
    }

    @Test func offlineNoticeDoesNotRefreshTailnet() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.coordinator.pendingTailnetRefresh == nil)
        #expect(harness.gateway.events == [.online(false)])
    }

    @Test func gatewayConnectResendRefreshesTailnet() async {
        let harness = Harness()
        harness.gateway.simulateConnected()
        await harness.coordinator.pendingTailnetRefresh?.value
        #expect(harness.gateway.events == [.online(true), .refresh])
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

    @Test func registerDuringTheLastStopRestartsTheSource() {
        let harness = Harness(register: false)
        let second = RecordingNetworkFollower()
        harness.coordinator.register(harness.follower)
        let coordinator = harness.coordinator
        harness.source.on(.beforeStop) { coordinator.register(second) }
        harness.coordinator.unregister(harness.follower)
        #expect(harness.source.isRunning)
        #expect(harness.coordinator.isSourceRunning)
        #expect(harness.coordinator.isRunning)
        #expect(harness.source.ops == [.start, .stop, .start])
    }

    @Test func unregisterDuringTheFirstStartStopsTheSource() {
        let harness = Harness(register: false)
        let coordinator = harness.coordinator
        let follower = harness.follower
        harness.source.on(.beforeStart) { coordinator.unregister(follower) }
        harness.coordinator.register(harness.follower)
        #expect(!harness.source.isRunning)
        #expect(!harness.coordinator.isSourceRunning)
        #expect(!harness.coordinator.isRunning)
        #expect(harness.source.ops == [.start, .stop])
    }

    @Test func synchronousEventFromStartDoesNotDeadlock() {
        let harness = Harness(register: false)
        let source = harness.source
        source.on(.afterStart) { source.emit(.path(Self.none)) }
        harness.coordinator.register(harness.follower)
        #expect(harness.follower.calls == [.unavailable])
        #expect(harness.coordinator.isSourceRunning)
    }

    @Test func eventsFromASupersededStartAreDropped() {
        let harness = Harness(register: false)
        let second = RecordingNetworkFollower()
        harness.coordinator.register(harness.follower)
        guard let stale = harness.source.lastHandler else {
            Issue.record("the source never started")
            return
        }
        let coordinator = harness.coordinator
        harness.source.on(.beforeStop) { coordinator.register(second) }
        harness.coordinator.unregister(harness.follower)
        #expect(harness.source.ops == [.start, .stop, .start])
        stale(.willSleep)
        #expect(second.calls.isEmpty)
        harness.source.emit(.willSleep)
        #expect(second.calls == [.unavailable])
    }

    @Test func gatewayConnectResendsTheCurrentState() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false])

        harness.gateway.dropNext = true
        harness.source.emit(.path(Self.wifi))
        await harness.settle()
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.attempted == [false, true])
        #expect(harness.gateway.sent == [false])

        harness.gateway.simulateConnected()
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false, true])

        harness.source.emit(.path(Self.none))
        await harness.coordinator.pendingGatewayNotice?.value
        harness.gateway.simulateConnected()
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false, true, false, false])
    }

    @Test func lastFollowerLeavingWhileOfflineTellsTheGatewayOnline() async {
        let harness = Harness()
        harness.source.emit(.path(Self.none))
        harness.coordinator.unregister(harness.follower)
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.sent == [false, true])
    }

    @Test func noticesArriveInTheOrderDecidedEvenWhenTheSinkIsSlow() async {
        let harness = Harness()
        harness.gateway.holdNext()
        harness.source.emit(.path(Self.none))
        await harness.gateway.waitUntilHeld()
        harness.coordinator.unregister(harness.follower)
        harness.gateway.simulateConnected()
        // The later notices wait behind the held one.
        #expect(harness.gateway.attempted == [false])
        harness.gateway.releaseHeld()
        await harness.coordinator.pendingGatewayNotice?.value
        #expect(harness.gateway.attempted == [false, true, true])
        #expect(harness.gateway.sent == [false, true, true])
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
