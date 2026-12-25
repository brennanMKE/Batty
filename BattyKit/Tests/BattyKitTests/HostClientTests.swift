// HostClientTests.swift

@testable import BattyKit
import Darwin
import Foundation
import HostProtocol
import Testing

/// Hands the client one end of a socket pair; the test plays the helper on
/// the other end.
nonisolated final class SocketPairOpener: HostChannelOpening, @unchecked Sendable {
    let helper: TestFrameClient
    private let clientFD: Int32

    init() {
        let (helper, fd) = TestFrameClient.pair()
        self.helper = helper
        self.clientFD = fd
    }

    private let once = HostOnce()

    /// Only once: a second open must never reuse a closed descriptor.
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        once.claim() ? completion(clientFD, nil) : completion(nil, "already opened")
    }
}

nonisolated struct FailingOpener: HostChannelOpening {
    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        completion(nil, "no helper")
    }
}

nonisolated struct HostClientTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))

    private func statuses(_ client: HostClient) -> AsyncMailbox<HostClient.Status> {
        let box = AsyncMailbox<HostClient.Status>()
        client.observeStatus { box.put($0) }
        return box
    }

    private func connected(clock: TestClock = TestClock()) async throws -> (HostClient, TestFrameClient, AsyncMailbox<HostClient.Status>) {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let status = statuses(client)
        client.start()
        guard case .hello(let hello)? = await opener.helper.next() else { throw CancellationError() }
        #expect(hello.protocolVersion == HostProtocolVersion.current)
        opener.helper.send(Self.ack)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        return (client, opener.helper, status)
    }

    @Test func helloThenHelloAckConnects() async throws {
        let (client, helper, _) = try await connected()
        #expect(client.currentStatus == .connected(helperPID: 4242, helperVersion: "test", protocolVersion: HostProtocolVersion.current))
        #expect(client.helperPID == 4242)
        helper.close()
    }

    @Test func mismatchedVersionReportsMismatchWithoutCrash() async throws {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current + 1)
        let status = statuses(client)
        client.start()
        guard case .hello(let hello)? = await opener.helper.next() else {
            Issue.record("no hello")
            return
        }
        #expect(hello.protocolVersion == HostProtocolVersion.current + 1)
        opener.helper.send(.error(HostErrorReply(code: .protocolMismatch, message: "v1 helper")))
        opener.helper.close()
        let mismatch = await status.next { if case .versionMismatch = $0 { true } else { false } }
        #expect(mismatch == .versionMismatch(helper: nil, app: HostProtocolVersion.current + 1))
        #expect(await Self.fallsBackToExec(client))
    }

    /// A Tab created while connecting hears that its frame wasn't sent, so
    /// it can fall back instead of failing (#0696 Phase 2).
    @Test func framesQueuedWhileConnectingReportFailure() async {
        let client = HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.send(.listSessions) { failed.put(true) }
        #expect(await failed.next() == true)
    }

    @Test func listSessionsWhileConnectingWaitsForTheConnection() async throws {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        client.start()
        client.listSessions { lists.put($0) }
        guard case .hello? = await opener.helper.next() else {
            Issue.record("no hello")
            return
        }
        opener.helper.send(Self.ack)
        guard case .listSessions? = await opener.helper.next() else {
            Issue.record("no listSessions after the ack")
            return
        }
        let info = HostSessionInfo(id: UUID(), pid: 9, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running)
        opener.helper.send(.sessions([info]))
        let list = await lists.next()
        #expect(list == .some([info]))
        opener.helper.close()
    }

    @Test func framesRouteToTheirTransport() async throws {
        let (client, helper, _) = try await connected()
        let first = HostSocketTransport(client: client)
        let second = HostSocketTransport(client: client)
        let firstEvents = AsyncMailbox<TransportEvent>()
        let secondEvents = AsyncMailbox<TransportEvent>()
        let a = UUID()
        let b = UUID()
        first.start(sessionID: a, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { firstEvents.put($0) }
        second.start(sessionID: b, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { secondEvents.put($0) }
        for _ in 0..<2 {
            guard case .create? = await helper.next() else {
                Issue.record("expected creates")
                return
            }
        }
        helper.send(.created(sessionID: a, pid: 11))
        helper.send(.output(sessionID: b, Data("to-b".utf8)))
        helper.send(.output(sessionID: a, Data("to-a".utf8)))
        #expect(await firstEvents.next() == .output(Data("to-a".utf8)))
        #expect(await secondEvents.next() == .output(Data("to-b".utf8)))
        #expect(first.shellPID == 11)
        helper.send(.exited(HostExited(sessionID: a, status: 2, runtimeMilliseconds: 5)))
        #expect(await firstEvents.next() == .exited(status: 2, runtimeMilliseconds: 5))
        #expect(first.shellPID == nil)

        first.sendInput(Data("x".utf8))
        first.resize(cols: 90, rows: 20, xpixel: 0, ypixel: 0)
        first.close()
        #expect(await helper.next() == .input(sessionID: a, Data("x".utf8)))
        #expect(await helper.next() == .resize(HostResize(sessionID: a, cols: 90, rows: 20)))
        #expect(await helper.next() == .close(sessionID: a))
        helper.close()
    }

    @Test func attachDeliversSnapshotsThenAttached() async throws {
        let (client, helper, _) = try await connected()
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        let id = UUID()
        transport.attach(sessionID: id) { events.put($0) }
        guard case .attach? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        let info = HostSessionInfo(id: id, pid: 31, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running)
        helper.send(.snapshot(sessionID: id, Data("a".utf8)))
        helper.send(.snapshot(sessionID: id, Data("b".utf8)))
        helper.send(.attached(info))
        #expect(await events.next() == .snapshot(Data("a".utf8)))
        #expect(await events.next() == .snapshot(Data("b".utf8)))
        #expect(await events.next() == .attached)
        #expect(transport.shellPID == 31)
        var ranMeanwhile = info
        ranMeanwhile.missedAlerts = MissedAlerts(.notification(title: "", body: "ask"), at: Date(timeIntervalSince1970: 5))
        helper.send(.attached(ranMeanwhile))
        #expect(await events.next() == .missedAlerts(try #require(ranMeanwhile.missedAlerts)))
        #expect(await events.next() == .attached)
        helper.close()
    }

    @Test func inputRefusedDoesNotEndTheTab() async throws {
        let (client, helper, _) = try await connected()
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        let id = UUID()
        transport.attach(sessionID: id) { events.put($0) }
        guard case .attach? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        helper.send(.error(HostErrorReply(code: .inputRefused, message: "m", sessionID: id)))
        helper.send(.output(sessionID: id, Data("still here".utf8)))
        #expect(await events.next() == .inputRefused)
        #expect(await events.next() == .output(Data("still here".utf8)))
        helper.close()
    }

    @Test func helloAckWithoutTheFieldMeansAnOlderHelper() async throws {
        let older = try JSONDecoder().decode(HostHelloAck.self, from: Data(#"{"protocolVersion":1,"helperVersion":"x","helperPID":7}"#.utf8))
        #expect(older.keepsAllInput == nil)
        let (client, helper, _) = try await connected()
        #expect(!client.helperKeepsAllInput)
        #expect(!HostSocketTransport(client: client).keepsAllInput)
        helper.close()

        let opener = SocketPairOpener()
        let newer = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let status = statuses(newer)
        newer.start()
        _ = await opener.helper.next()
        opener.helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 1, keepsAllInput: true)))
        _ = await status.next { if case .connected = $0 { true } else { false } }
        #expect(newer.helperKeepsAllInput)
        opener.helper.close()
        _ = await status.next { if case .unavailable = $0 { true } else { false } }
        #expect(!newer.helperKeepsAllInput)
    }

    /// What an app from before `inputRefused` does with it.
    @Test func anUnknownErrorCodeIsIgnored() async throws {
        let (client, helper, _) = try await connected()
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        let id = UUID()
        transport.attach(sessionID: id) { events.put($0) }
        guard case .attach? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        let frame = HostFrame(type: .error, payload: Data(#"{"code":"fromTheFuture","message":"m","sessionID":"\#(id.uuidString)"}"#.utf8)).encoded()
        #expect(frame.withUnsafeBytes { Darwin.write(helper.fd, $0.baseAddress, $0.count) } == frame.count)
        helper.send(.output(sessionID: id, Data("on".utf8)))
        #expect(await events.next() == .output(Data("on".utf8)))
        helper.close()
    }

    @Test func messagesWaitForHelloAck() async throws {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        client.start()
        let transport = HostSocketTransport(client: client)
        let id = UUID()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { _ in }
        guard case .hello? = await opener.helper.next() else {
            Issue.record("hello must come first")
            return
        }
        opener.helper.send(Self.ack)
        guard case .create(let create)? = await opener.helper.next() else {
            Issue.record("the create waits for the ack")
            return
        }
        #expect(create.sessionID == id)
        opener.helper.close()
    }

    @Test func eofMovesToUnavailableAndFailsTransports() async throws {
        let (client, helper, status) = try await connected()
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        transport.attach(sessionID: UUID(), events: { events.put($0) })
        _ = await helper.next()
        helper.close()
        let lost = await status.next { if case .unavailable = $0 { true } else { false } }
        #expect(lost != nil)
        guard case .failed? = await events.next() else {
            Issue.record("the transport should fail")
            return
        }
        #expect(await Self.fallsBackToExec(client))
    }

    @Test func unreachableHelperIsUnavailable() async {
        let client = HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard)
        let status = statuses(client)
        client.start()
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } == .unavailable("no helper"))
    }

    @Test func heartbeatSentWhenDue() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        #expect(await helper.next() == .heartbeat)
        _ = client
        helper.close()
    }

    @Test func peerDroppedAfterThreeMissedBeats() async throws {
        let clock = TestClock()
        let (client, helper, status) = try await connected(clock: clock)
        defer { withExtendedLifetime(client) {} }
        // Sent at 5, 10 and 15 s and never answered. A check reads the clock
        // when it runs, so each one has to run before the clock moves on.
        for _ in 0..<3 {
            await tick(clock)
            #expect(await helper.next() == .heartbeat)
        }
        client.queue.sync {}
        #expect(client.currentStatus == Self.connectedStatus)
        // Not `tick`: this check ends the loop, so nothing sleeps again.
        await clock.advance(by: .seconds(5))
        let dead = await status.next { if case .unavailable = $0 { true } else { false } }
        #expect(dead == .unavailable("The terminal helper stopped answering."))
        helper.close()
    }

    private static let connectedStatus = HostClient.Status.connected(helperPID: 4242, helperVersion: "test", protocolVersion: HostProtocolVersion.current)

    /// One heartbeat interval. The loop sleeps again only after it queued its
    /// check on the client's queue, so the check is queued once this returns.
    private func tick(_ clock: TestClock) async {
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        #expect(await clock.waitForSleepers(1))
    }

    @Test func aMacThatSleptKeepsItsHelper() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.sleepMac(for: .seconds(3600))
        #expect(await clock.waitForSleepers(1))
        #expect(await helper.next() == .heartbeat)
        client.queue.sync {}
        #expect(client.currentStatus == Self.connectedStatus)
        helper.close()
    }

    @Test func aHeartbeatSentJustBeforeSleepIsNotAMiss() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        await tick(clock)
        #expect(await helper.next() == .heartbeat)
        await clock.sleepMac(for: .seconds(3600))
        #expect(await clock.waitForSleepers(1))
        client.queue.sync {}
        #expect(client.currentStatus == Self.connectedStatus)

        helper.send(.heartbeat)
        for _ in 0..<3 {
            await tick(clock)
            client.queue.sync {}
        }
        #expect(client.currentStatus == Self.connectedStatus)
        helper.close()
    }

    @Test func anHourWithoutATickKeepsTheHelper() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(3600))
        #expect(await helper.next() == .heartbeat)
        client.queue.sync {}
        #expect(client.currentStatus == Self.connectedStatus)
        helper.close()
    }

    /// Batty and the helper both stood still with one heartbeat on its way:
    /// nothing waits in the socket yet.
    @Test func oneUnansweredHeartbeatIsNotAHungHelper() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        await tick(clock)
        #expect(await helper.next() == .heartbeat)
        await clock.advance(by: .seconds(3600))
        #expect(await helper.next() == .heartbeat)
        client.queue.sync {}
        #expect(client.currentStatus == Self.connectedStatus)
        helper.close()
    }

    /// Batty stood still with enough heartbeats outstanding to give the
    /// helper up: the checks run before the read of the answer.
    @Test func anAnswerWaitingInTheSocketCounts() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        let transport = HostSocketTransport(client: client)
        let events = AsyncMailbox<TransportEvent>()
        let id = UUID()
        transport.attach(sessionID: id) { events.put($0) }
        guard case .attach? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        for _ in 0..<3 {
            await tick(clock)
            #expect(await helper.next() == .heartbeat)
        }

        client.queue.suspend()
        for _ in 0..<4 { await tick(clock) }
        helper.send(.output(sessionID: id, Data("answer".utf8)))
        client.queue.resume()

        #expect(await events.next() == .output(Data("answer".utf8)))
        #expect(client.currentStatus == Self.connectedStatus)
        await tick(clock)
        #expect(await helper.next() == .heartbeat)
        helper.close()
    }

    /// A Tab's parse holds the client's queue for 20 s while the helper's
    /// answer waits in the socket.
    @Test func aParseThatHeldTheQueueDoesNotLoseTheHelper() async throws {
        let clock = TestClock()
        let (client, helper, _) = try await connected(clock: clock)
        let sink = BlockingSink()
        let transport = HostSocketTransport(client: client)
        let bridge = HostTerminalBridge(tabID: UUID(), inputs: Self.inputs, transport: transport, mode: .reattach)
        bridge.setSink(sink)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        guard case .attach(let id, _)? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        helper.send(.snapshot(sessionID: id, Data("replay".utf8)))
        helper.send(.attached(HostSessionInfo(id: id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running)))
        #expect(await sink.entered.next() != nil)
        for _ in 0..<4 { await tick(clock) }
        helper.send(.heartbeat)
        sink.release()
        let status = await awaitBoundedValue {
            await withCheckedContinuation { continuation in
                client.queue.async { continuation.resume(returning: client.currentStatus) }
            }
        }
        #expect(status == Self.connectedStatus)
        withExtendedLifetime(bridge) {}
        helper.close()
    }

    /// A restored Tab closed before it ever attached (never shown) still
    /// ends its Terminal Session in the helper.
    @Test func restoredTransportClosedBeforeAttachSendsClose() async throws {
        let (client, helper, _) = try await connected()
        let id = UUID()
        let transport = HostSocketTransport(client: client, restoredSessionID: id)
        transport.close()
        transport.close()
        client.send(.heartbeat)
        #expect(await helper.next() == .close(sessionID: id))
        #expect(await helper.next() == .heartbeat)
        helper.close()
    }

    /// While a Tab's parse holds the client's queue (which can wait on the
    /// main thread), the status read and the quit flush must not wait on
    /// that queue.
    @Test func statusAndQuitFlushDoNotWaitBehindABlockedParse() async throws {
        let (client, helper, _) = try await connected()
        let sink = BlockingSink()
        let transport = HostSocketTransport(client: client)
        let bridge = HostTerminalBridge(tabID: UUID(), inputs: Self.inputs, transport: transport, mode: .reattach)
        bridge.setSink(sink)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        guard case .attach(let id, _)? = await helper.next() else {
            Issue.record("expected attach")
            return
        }
        helper.send(.snapshot(sessionID: id, Data("replay".utf8)))
        helper.send(.attached(HostSessionInfo(id: id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running)))
        #expect(await sink.entered.next() != nil)

        let status = await awaitBoundedValue {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: client.currentStatus) }
            }
        }
        #expect(status == .connected(helperPID: 4242, helperVersion: "test", protocolVersion: HostProtocolVersion.current))
        let flushedWhileBlocked = await awaitBoundedValue {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: client.flushPending(timeout: 0.05)) }
            }
        }
        #expect(flushedWhileBlocked == false)

        sink.release()
        let flushed = await awaitBoundedValue {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async { continuation.resume(returning: client.flushPending(timeout: TestBounds.hangGuard)) }
            }
        }
        #expect(flushed == true)
        withExtendedLifetime(bridge) {}
        helper.close()
    }

    @MainActor
    static func fallsBackToExec(_ client: HostClient) -> Bool {
        HostBridgeFactory.helper(client).make(UUID(), inputs) == nil
    }

    static let inputs = HostSpawnInputs(tabID: UUID(), paneID: nil, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: [:], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")
}

/// A surface whose parse doesn't finish until the test releases it, like
/// one waiting on a main-thread tick.
nonisolated final class BlockingSink: HostSurfaceSink, @unchecked Sendable {
    let entered = AsyncMailbox<Void>()
    private let gate = DispatchSemaphore(value: 0)

    func receive(_ data: Data) {}
    func discardPendingOutput() -> Int { 0 }
    func finish(exitCode: UInt32, runtimeMilliseconds: UInt64) {}

    func receiveReplay(_ data: Data) {
        block()
    }

    func waitForPendingOutput() -> Bool {
        block()
        return true
    }

    private func block() {
        entered.put(())
        _ = gate.wait(timeout: .now() + TestBounds.hangGuard * 2)
    }

    func release() {
        gate.signal()
    }
}

/// Fails the first `failures` opens, then hands out a fresh socket pair per
/// open, each with its own helper end.
nonisolated final class SequenceOpener: HostChannelOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var failuresLeft: Int
    private(set) var opens = 0
    let helpers = AsyncMailbox<TestFrameClient>()

    init(failures: Int) {
        self.failuresLeft = failures
    }

    var openCount: Int { lock.withLock { opens } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        let fail = lock.withLock { () -> Bool in
            opens += 1
            guard failuresLeft > 0 else { return false }
            failuresLeft -= 1
            return true
        }
        if fail {
            completion(nil, "rejected (-67065)")
            return
        }
        let (helper, fd) = TestFrameClient.pair()
        helpers.put(helper)
        completion(fd, nil)
    }
}

nonisolated final class NudgeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func nudge() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Stands in for BattyHost's ready notification. `fire()` runs the handler
/// on its queue even after a cancel, so a test can prove the client ignores it.
nonisolated final class ManualHostReadySignal: HostReadySignaling, @unchecked Sendable {
    private struct Observation: HostReadyObservation {
        let owner: ManualHostReadySignal
        func cancel() { owner.lock.withLock { owner.cancels += 1 } }
    }

    fileprivate let lock = NSLock()
    fileprivate var cancels = 0
    private var observes = 0
    private var registered: (queue: DispatchQueue, handler: @Sendable () -> Void)?

    var observeCount: Int { lock.withLock { observes } }
    var cancelCount: Int { lock.withLock { cancels } }

    func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation {
        lock.withLock {
            observes += 1
            registered = (queue, handler)
        }
        return Observation(owner: self)
    }

    func fire() {
        guard let registered = lock.withLock({ registered }) else { return }
        registered.queue.async { registered.handler() }
    }
}

/// Holds every open until the test fails it.
nonisolated final class HeldOpener: HostChannelOpening, @unchecked Sendable {
    let opens = AsyncMailbox<@Sendable (Int32?, String?) -> Void>()
    private let lock = NSLock()
    private var count = 0

    var openCount: Int { lock.withLock { count } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        lock.withLock { count += 1 }
        opens.put(completion)
    }
}

/// The bounded connect retry while an updated helper restarts itself (#0716).
nonisolated struct HostClientRetryTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))

    private func statuses(_ client: HostClient) -> AsyncMailbox<HostClient.Status> {
        let box = AsyncMailbox<HostClient.Status>()
        client.observeStatus { box.put($0) }
        return box
    }

    private func client(_ opener: any HostChannelOpening, clock: TestClock, nudges: NudgeCounter = NudgeCounter()) -> HostClient {
        HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: .standard, nudge: { nudges.nudge() })
    }

    private func client(_ opener: any HostChannelOpening, clock: TestClock, ready: ManualHostReadySignal, retry: HostConnectRetryPolicy = .standard) -> HostClient {
        HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: retry, ready: ready)
    }

    @Test func readyEventRetriesWithoutWaitingOutTheBackoff() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 1)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready)
        let status = statuses(client)
        client.start()
        #expect(await clock.waitForSleepers(1))
        ready.fire()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else {
            Issue.record("no attempt on the ready event")
            return
        }
        // Once connected, the heartbeat sleeps on this clock.
        #expect(clock.pendingCount == 0)
        helper.send(Self.ack)
        #expect(await status.next { if case .connected = $0 { true } else { false } } != nil)
        #expect(opener.openCount == 2)
        helper.close()
    }

    @Test func connectingOnTheReadyEventLeavesNoRetryTimer() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 1)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready)
        let status = statuses(client)
        client.start()
        #expect(await clock.waitForSleepers(1))
        ready.fire()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else {
            Issue.record("no attempt on the ready event")
            return
        }
        helper.send(Self.ack)
        #expect(await status.next { if case .connected = $0 { true } else { false } } != nil)
        // The longest retry delay; the first heartbeat is due only at 5 s.
        #expect(await clock.advance(by: .seconds(2)) == 0)
        client.queue.sync {}
        #expect({ if case .connected = client.currentStatus { true } else { false } }())
        #expect(opener.openCount == 2)
        helper.close()
    }

    @Test func readyDuringAnAttemptRetriesAtOnceAfterItFails() async {
        let clock = TestClock()
        let opener = HeldOpener()
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready)
        client.start()
        guard let first = await opener.opens.next() else {
            Issue.record("no first attempt")
            return
        }
        ready.fire()
        client.queue.sync {}
        first(nil, "rejected (-67065)")
        guard let second = await opener.opens.next() else {
            Issue.record("no retry after the failed attempt")
            return
        }
        #expect(clock.pendingCount == 0)
        #expect(opener.openCount == 2)
        second(nil, "rejected (-67065)")
        #expect(await clock.waitForSleepers(1))
    }

    @Test func readyIsIgnoredOnceConnected() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 0)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready)
        let status = statuses(client)
        client.start()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(Self.ack)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        #expect(ready.cancelCount == 1)
        ready.fire()
        client.queue.sync {}
        #expect(opener.openCount == 1)
        helper.close()
    }

    @Test func readyIsObservedOnlyWhileConnecting() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: .max)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready, retry: HostConnectRetryPolicy(delays: [0.25], bound: 0.5))
        let status = statuses(client)
        client.start()
        client.queue.sync {}
        #expect(ready.observeCount == 1)
        #expect(ready.cancelCount == 0)
        for _ in 0..<2 {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .milliseconds(250)) == 1)
        }
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(ready.cancelCount == 1)
        #expect(ready.observeCount == 1)
    }

    @Test func readyRetriesStillRespectTheBound() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: .max)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, ready: ready, retry: HostConnectRetryPolicy(delays: [1], bound: 2))
        let status = statuses(client)
        client.start()
        for _ in 0..<2 {
            #expect(await clock.waitForSleepers(1))
            ready.fire()
            client.queue.sync {}
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(1)) == 1)
        }
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } == .unavailable("rejected (-67065)"))
        #expect(opener.openCount == 5)
        #expect(clock.pendingCount == 0)
    }

    @Test func unreachableHelperIsRetriedWithinTheBound() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 2)
        let client = client(opener, clock: clock)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        client.start()
        client.listSessions { lists.put($0) }
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(250)) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(500)) == 1)
        guard let helper = await opener.helpers.next() else {
            Issue.record("no third attempt")
            return
        }
        guard case .hello? = await helper.next() else {
            Issue.record("no hello")
            return
        }
        helper.send(Self.ack)
        guard case .listSessions? = await helper.next() else {
            Issue.record("the queued list wasn't sent")
            return
        }
        let info = HostSessionInfo(id: UUID(), pid: 9, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running)
        helper.send(.sessions([info]))
        #expect(await lists.next() == .some([info]))
        #expect(opener.openCount == 3)
        helper.close()
    }

    @Test func aConnectCycleDoesNotCountSleep() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 2)
        let client = client(opener, clock: clock)
        client.start()
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.sleepMac(for: .seconds(3600)) == 1)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(500)) == 1)
        guard let helper = await opener.helpers.next() else {
            Issue.record("no third attempt")
            return
        }
        guard case .hello? = await helper.next() else {
            Issue.record("no hello")
            return
        }
        #expect(opener.openCount == 3)
        withExtendedLifetime(client) {}
        helper.close()
    }

    @Test func retryGivesUpAfterTheBound() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: .max)
        let client = client(opener, clock: clock)
        let status = statuses(client)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        // Each attempt fails at once; advancing 2 s releases each retry. The
        // tenth sleep starts at 18 s (18 + 2 <= 20); the attempt at 20 s is
        // the last.
        for _ in 0..<10 {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(2)) == 1)
        }
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } == .unavailable("rejected (-67065)"))
        #expect(await lists.next() == .some(nil))
        #expect(await failed.next() == true)
        #expect(opener.openCount == 11)
    }

    @Test func eachFailedAttemptNudgesTheHelper() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 2)
        let nudges = NudgeCounter()
        let client = client(opener, clock: clock, nudges: nudges)
        client.start()
        #expect(await clock.waitForSleepers(1))
        #expect(nudges.value == 1)
        await clock.advance(by: .milliseconds(250))
        #expect(await clock.waitForSleepers(1))
        #expect(nudges.value == 2)
        await clock.advance(by: .milliseconds(500))
        guard let helper = await opener.helpers.next() else { return }
        _ = await helper.next()
        helper.send(Self.ack)
        let status = statuses(client)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        #expect(nudges.value == 2)
        helper.close()
    }

    @Test func closeBeforeHelloAckIsRetried() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 0)
        let client = client(opener, clock: clock)
        let status = statuses(client)
        client.start()
        guard let first = await opener.helpers.next(), case .hello? = await first.next() else { return }
        first.close()
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .milliseconds(250))
        guard let second = await opener.helpers.next(), case .hello? = await second.next() else {
            Issue.record("no retry after the close")
            return
        }
        second.send(Self.ack)
        #expect(await status.next { if case .connected = $0 { true } else { false } } != nil)
        second.close()
    }

    @Test func versionMismatchIsNotRetried() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 0)
        let client = client(opener, clock: clock)
        let status = statuses(client)
        client.start()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(.error(HostErrorReply(code: .protocolMismatch, message: "v2 helper")))
        helper.close()
        #expect(await status.next { if case .versionMismatch = $0 { true } else { false } } != nil)
        client.send(.heartbeat)
        #expect(opener.openCount == 1)
    }

    @Test func lossAfterHelloAckIsNotRetried() async {
        let clock = TestClock()
        let opener = SequenceOpener(failures: 0)
        let client = client(opener, clock: clock)
        let status = statuses(client)
        client.start()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(Self.ack)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        helper.close()
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(opener.openCount == 1)
    }
}

/// Each open plays the next scripted outcome; the last one repeats.
nonisolated final class ScriptedOpener: HostChannelOpening, @unchecked Sendable {
    enum Outcome: Sendable {
        case reject(peer: pid_t)
        case unreachable
        case connect
    }

    private let lock = NSLock()
    private var script: [Outcome]
    private var opens = 0
    let helpers = AsyncMailbox<TestFrameClient>()

    init(_ script: [Outcome]) {
        self.script = script
    }

    var openCount: Int { lock.withLock { opens } }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        openReportingPeer { fd, failure in completion(fd, failure?.reason) }
    }

    func openReportingPeer(completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        let outcome = lock.withLock { () -> Outcome in
            opens += 1
            return script.count > 1 ? script.removeFirst() : script[0]
        }
        switch outcome {
        case .reject(let peer):
            completion(nil, HostChannelOpenFailure(reason: "Couldn't communicate with a helper application.", peerPID: peer, rejected: true))
        case .unreachable:
            completion(nil, HostChannelOpenFailure(reason: "Couldn't communicate with a helper application."))
        case .connect:
            let (helper, fd) = TestFrameClient.pair()
            helpers.put(helper)
            completion(fd, nil)
        }
    }
}

/// Records each failure; the test completes the recovery when it chooses.
nonisolated final class FakeRecovery: HostConnectRecovering, @unchecked Sendable {
    let failures = AsyncMailbox<HostConnectFailure>()
    private let lock = NSLock()
    private var completions: [@Sendable (Bool) -> Void] = []
    private var tokens: [HostRecoveryCancellation] = []
    private var calls = 0
    private var locates = 0
    private let atOnce: Bool
    private let extraPatience: TimeInterval
    private var patienceCount = 0
    private let located: pid_t?
    private let foreign: Set<pid_t>

    /// `located` is what launchd reports for a pid-0 rejection; a rejection
    /// whose peers are all in `foreign` is replaced at once.
    init(atOnce: Bool = false, located: pid_t? = nil, foreign: Set<pid_t> = [], patience: TimeInterval = 0) {
        self.extraPatience = patience
        self.atOnce = atOnce
        self.located = located
        self.foreign = foreign
    }

    var locateCalls: Int { lock.withLock { locates } }
    var patienceCalls: Int { lock.withLock { patienceCount } }

    func patience(for failure: HostConnectFailure) -> TimeInterval {
        lock.withLock { patienceCount += 1 }
        return extraPatience
    }

    func locateRejectingHelper() -> pid_t? {
        lock.withLock { locates += 1 }
        return located
    }

    var callCount: Int { lock.withLock { calls } }
    var cancellations: [HostRecoveryCancellation] { lock.withLock { tokens } }

    func replacesAtOnce(_ failure: HostConnectFailure) -> Bool {
        atOnce || (!failure.rejectedPeers.isEmpty && failure.rejectedPeers.isSubset(of: foreign))
    }

    func identify(_ pid: pid_t) -> HostPeerRecord? {
        HostPeerRecord(pid: pid, path: "/stale/BattyHost", startTime: 7)
    }

    func recover(_ failure: HostConnectFailure, cancellation: HostRecoveryCancellation, completion: @escaping @Sendable (Bool) -> Void) {
        lock.withLock {
            calls += 1
            completions.append(completion)
            tokens.append(cancellation)
        }
        failures.put(failure)
    }

    func complete(_ replaced: Bool) {
        let completion = lock.withLock { completions.isEmpty ? nil : completions.removeFirst() }
        completion?(replaced)
    }
}

/// Replacing a rejected or unreachable helper once per launch (#0965).
nonisolated struct HostClientRecoveryTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))
    private static let rejectedTwice: [ScriptedOpener.Outcome] = Array(repeating: .reject(peer: 82523), count: 11)

    private func statuses(_ client: HostClient) -> AsyncMailbox<HostClient.Status> {
        let box = AsyncMailbox<HostClient.Status>()
        client.observeStatus { box.put($0) }
        return box
    }

    private func client(_ opener: ScriptedOpener, clock: TestClock, recovery: FakeRecovery, protocolVersion: Int = HostProtocolVersion.current, ready: any HostReadySignaling = NoHostReadySignal()) -> HostClient {
        HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: protocolVersion, retry: .standard, ready: ready, recovery: recovery)
    }

    /// The ten retry sleeps of one 20 s budget.
    private func runOutTheBudget(_ clock: TestClock) async {
        for _ in 0..<10 {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(2)) == 1)
        }
    }

    private func connectAfterRecovery(_ opener: ScriptedOpener, lists: AsyncMailbox<[HostSessionInfo]?>, failed: AsyncMailbox<Bool>, client: HostClient) async {
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else {
            Issue.record("no attempt after the replacement")
            return
        }
        helper.send(Self.ack)
        guard case .listSessions? = await helper.next() else {
            Issue.record("the queued list wasn't sent")
            return
        }
        guard case .heartbeat? = await helper.next() else {
            Issue.record("the queued frame wasn't sent")
            return
        }
        helper.send(.sessions([]))
        #expect(await lists.next() == .some([]))
        #expect(client.flushPending())
        #expect(failed.buffered.isEmpty)
        helper.close()
    }

    @Test func rejectedThenReplacedThenConnected() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Self.rejectedTwice + [.connect])
        let recovery = FakeRecovery()
        let client = client(opener, clock: clock, recovery: recovery)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        await runOutTheBudget(clock)
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers == [82523])
        #expect(failure.rejectedIdentities == [82523: HostPeerRecord(pid: 82523, path: "/stale/BattyHost", startTime: 7)])
        #expect(failure.reasonCounts["Couldn't communicate with a helper application."] == 11)
        #expect(client.currentStatus == .connecting)
        recovery.complete(true)
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
        #expect(recovery.callCount == 1)
    }

    @Test func foreignRejectionIsReplacedWithoutWaitingOutTheBudget() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 82523), .connect])
        let recovery = FakeRecovery(atOnce: true)
        let client = client(opener, clock: clock, recovery: recovery)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(opener.openCount == 1)
        #expect(clock.pendingCount == 0)
        recovery.complete(true)
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
    }

    @Test func aPidZeroRejectionUsesTheLaunchdPidAndReplacesAForeignHelperAtOnce() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 0), .connect])
        let recovery = FakeRecovery(located: 82523, foreign: [82523])
        let client = client(opener, clock: clock, recovery: recovery)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers == [82523])
        #expect(failure.rejectedIdentities[82523] != nil)
        #expect(opener.openCount == 1)
        #expect(clock.pendingCount == 0)
        recovery.complete(true)
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
    }

    @Test func aPidZeroRejectionFromTheOwnPathStillWaitsOutTheBudget() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .reject(peer: 0), count: 11) + [.connect])
        let recovery = FakeRecovery(located: 82523)
        let client = client(opener, clock: clock, recovery: recovery)
        client.start()
        await runOutTheBudget(clock)
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers == [82523])
        #expect(opener.openCount == 11)
        recovery.complete(false)
    }

    @Test func aPidZeroRejectionWithNoLaunchdPidWaitsAsBefore() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .reject(peer: 0), count: 11) + [.connect])
        let recovery = FakeRecovery(located: nil, foreign: [82523])
        let client = client(opener, clock: clock, recovery: recovery)
        client.start()
        await runOutTheBudget(clock)
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers.isEmpty)
        #expect(opener.openCount == 11)
        recovery.complete(false)
    }

    @Test func theRejectingHelperIsLocatedOncePerCycle() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .reject(peer: 0), count: 11) + Array(repeating: .reject(peer: 0), count: 2) + [.connect])
        let recovery = FakeRecovery(located: 82523)
        let client = client(opener, clock: clock, recovery: recovery)
        client.start()
        await runOutTheBudget(clock)
        guard await recovery.failures.next() != nil else {
            Issue.record("no recovery")
            return
        }
        #expect(recovery.locateCalls == 1)
        recovery.complete(true)
        #expect(await clock.waitForSleepers(1))
        #expect(recovery.locateCalls == 2)
    }

    @Test func anUnreachableHelperIsNeverLocated() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .unreachable, count: 11) + [.connect])
        let recovery = FakeRecovery(located: 82523, foreign: [82523])
        let client = client(opener, clock: clock, recovery: recovery)
        client.start()
        await runOutTheBudget(clock)
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .unreachable)
        #expect(recovery.locateCalls == 0)
        recovery.complete(false)
    }

    @Test func unreachableThenReplacedThenConnected() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .unreachable, count: 11) + [.connect])
        let recovery = FakeRecovery(atOnce: true)
        let client = client(opener, clock: clock, recovery: recovery)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        // Unreachable is never final at once, whatever the recovery says.
        await runOutTheBudget(clock)
        guard let failure = await recovery.failures.next() else {
            Issue.record("no recovery")
            return
        }
        #expect(failure.kind == .unreachable)
        #expect(failure.rejectedPeers.isEmpty)
        #expect(opener.openCount == 11)
        recovery.complete(true)
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
    }

    /// Batty's own helper that has yet to switch gets 40 s more, once per
    /// launch; the Tabs say that they wait.
    @Test func extraPatienceIsAddedOnce() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 82523)])
        let recovery = FakeRecovery(patience: 40)
        let client = client(opener, clock: clock, recovery: recovery)
        let status = statuses(client)
        let delayed = AsyncMailbox<Bool>()
        client.whenDelayed(UUID()) { delayed.put(true) }
        client.start()
        await runOutTheBudget(clock)
        #expect(await delayed.next() == true)
        #expect(recovery.callCount == 0)
        for _ in 0..<20 {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(2)) == 1)
        }
        #expect(await recovery.failures.next()?.kind == .rejected)
        #expect(clock.uptime == .seconds(60))
        #expect(opener.openCount == 31)
        recovery.complete(false)
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)

        client.start()
        await runOutTheBudget(clock)
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(opener.openCount == 42)
        #expect(recovery.patienceCalls == 1)
    }

    @Test func aHelperThatSwitchesDuringThePatienceIsUsed() async {
        let clock = TestClock()
        let opener = ScriptedOpener(Array(repeating: .reject(peer: 82523), count: 15) + [.connect])
        let recovery = FakeRecovery(patience: 40)
        let client = client(opener, clock: clock, recovery: recovery)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        await runOutTheBudget(clock)
        for _ in 0..<5 {
            #expect(await clock.waitForSleepers(1))
            #expect(await clock.advance(by: .seconds(2)) == 1)
        }
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
        #expect(recovery.callCount == 0)
    }

    @Test func replacementFailsThenFallsBackOncePerLaunch() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 82523)])
        let recovery = FakeRecovery()
        let client = client(opener, clock: clock, recovery: recovery)
        let status = statuses(client)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        await runOutTheBudget(clock)
        #expect(await recovery.failures.next() != nil)
        recovery.complete(false)
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } == .unavailable("Couldn't communicate with a helper application."))
        #expect(await failed.next() == true)
        #expect(await lists.next() == .some(nil))
        client.start()
        await runOutTheBudget(clock)
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(recovery.callCount == 1)
        #expect(opener.openCount == 22)
    }

    @Test func replacedButStillRejectedFallsBackWithoutASecondReplacement() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 82523)])
        let recovery = FakeRecovery()
        let client = client(opener, clock: clock, recovery: recovery)
        let status = statuses(client)
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.send(.heartbeat) { failed.put(true) }
        await runOutTheBudget(clock)
        #expect(await recovery.failures.next() != nil)
        recovery.complete(true)
        await runOutTheBudget(clock)
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(await failed.next() == true)
        #expect(failed.buffered.isEmpty)
        #expect(recovery.callCount == 1)
    }

    /// A protocol mismatch means the helper passed the code-signing check:
    /// the app never replaces it.
    @Test func versionMismatchIsNeverReplaced() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.connect])
        let recovery = FakeRecovery(atOnce: true)
        let client = client(opener, clock: clock, recovery: recovery)
        let status = statuses(client)
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.send(.heartbeat) { failed.put(true) }
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(.error(HostErrorReply(code: .protocolMismatch, message: "v2 helper")))
        #expect(await status.next { if case .versionMismatch = $0 { true } else { false } } != nil)
        #expect(await failed.next() == true)
        helper.close()
        #expect(recovery.callCount == 0)
        #expect(opener.openCount == 1)
    }

    /// The ready signal during a replacement (a helper that re-exec'd and
    /// passes) cancels it, and the client connects normally.
    @Test func readyDuringAReplacementCancelsItAndConnects() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.reject(peer: 82523), .connect])
        let recovery = FakeRecovery(atOnce: true)
        let ready = ManualHostReadySignal()
        let client = client(opener, clock: clock, recovery: recovery, ready: ready)
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let failed = AsyncMailbox<Bool>()
        client.start()
        client.listSessions { lists.put($0) }
        client.send(.heartbeat) { failed.put(true) }
        #expect(await recovery.failures.next() != nil)
        #expect(recovery.cancellations.first?.isCancelled == false)
        ready.fire()
        await connectAfterRecovery(opener, lists: lists, failed: failed, client: client)
        #expect(recovery.cancellations.first?.isCancelled == true)
        // The cancelled recovery's late completion starts nothing.
        recovery.complete(true)
        // The completion hops onto the client's queue; this runs after it.
        _ = client.flushPending()
        #expect(opener.openCount == 2)
        #expect(recovery.callCount == 1)
    }

    @Test func pretendProtocolMismatchIsNotReplaced() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.connect])
        let recovery = FakeRecovery()
        let client = client(opener, clock: clock, recovery: recovery, protocolVersion: HostProtocolVersion.current + 1)
        let status = statuses(client)
        client.start()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(.error(HostErrorReply(code: .protocolMismatch, message: "v1 helper")))
        helper.close()
        #expect(await status.next { if case .versionMismatch = $0 { true } else { false } } != nil)
        #expect(recovery.callCount == 0)
    }

    @Test func aDropAfterHelloAckNeverReplaces() async {
        let clock = TestClock()
        let opener = ScriptedOpener([.connect])
        let recovery = FakeRecovery(atOnce: true)
        let client = client(opener, clock: clock, recovery: recovery)
        let status = statuses(client)
        client.start()
        guard let helper = await opener.helpers.next(), case .hello? = await helper.next() else { return }
        helper.send(Self.ack)
        _ = await status.next { if case .connected = $0 { true } else { false } }
        helper.close()
        #expect(await status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(recovery.callCount == 0)
        #expect(opener.openCount == 1)
    }
}

nonisolated struct HostConnectAttemptLogTests {
    @Test func countsReasonsAndRejectingPeers() {
        var log = HostConnectAttemptLog()
        #expect(log.record(HostChannelOpenFailure(reason: "a", peerPID: 7, rejected: true)) == 7)
        #expect(log.record(HostChannelOpenFailure(reason: "a", peerPID: 7, rejected: true)) == nil)
        #expect(log.record(HostChannelOpenFailure(reason: "b")) == nil)
        let failure = log.failure()
        #expect(failure.kind == .rejected)
        #expect(failure.rejectedPeers == [7])
        #expect(failure.reasonCounts == ["a": 2, "b": 1])
        #expect(failure.lastReason == "b")
        #expect(log.summary(elapsed: 20) == "giving up after 3 attempts in 20.0s; reasons: a x2, b x1")
    }

    @Test func noRejectionIsUnreachable() {
        var log = HostConnectAttemptLog()
        log.record(HostChannelOpenFailure(reason: "gone"))
        #expect(log.failure().kind == .unreachable)
        #expect(log.failure(kind: .versionMismatch).kind == .versionMismatch)
        #expect(HostConnectAttemptLog().summary(elapsed: 0) == "giving up after 0 attempts in 0.0s; reasons: none")
    }
}

nonisolated struct HostChannelFailureTests {
    @Test func describesDomainCodeDebugAndUnderlying() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 3)
        let error = NSError(domain: NSCocoaErrorDomain, code: 4099, userInfo: ["NSDebugDescription": "failed at lookup with error 3", NSUnderlyingErrorKey: underlying])
        let line = HostChannelFailure.describe(error, site: "error", peerPID: 0)
        #expect(line.contains("site=error"))
        #expect(line.contains("domain=\(NSCocoaErrorDomain) code=4099"))
        #expect(line.contains("debug=failed at lookup with error 3"))
        #expect(line.contains("underlying=\(NSPOSIXErrorDomain) 3"))
    }

    @Test func codeSigningFailureIsARejection() {
        let error = NSError(domain: NSCocoaErrorDomain, code: HostChannelFailure.codeSigningRequirementFailure)
        #expect(HostChannelFailure.isRejection(error, peerPID: 0))
    }

    @Test func invalidWithAPeerIsARejectionAndWithoutOneIsNot() {
        let error = NSError(domain: NSCocoaErrorDomain, code: HostChannelFailure.invalid)
        #expect(HostChannelFailure.isRejection(error, peerPID: 82523))
        #expect(!HostChannelFailure.isRejection(error, peerPID: 0))
        #expect(!HostChannelFailure.isRejection(NSError(domain: NSPOSIXErrorDomain, code: 4099), peerPID: 82523))
    }
}
