// RemoteCreateWaitTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A server that lists what it runs and answers each create as told, in
/// order; a create nothing was told for makes a terminal.
nonisolated final class ScriptedCreateServer: RemoteGatewayChannel, @unchecked Sendable {
    enum Answer: Sendable {
        case make(TerminalUsage?)
        case refuse(GatewayCallError)
        /// Makes a terminal, and the answer is lost.
        case lose
        /// The first create hasn't begun when its answer is given up; it goes
        /// on at `finishLate`.
        case late
        /// No answer until `answerHeld`, or until its caller is cancelled.
        case hold
    }

    let inner = FakeRemoteChannel()
    /// The body of each create, once it arrived.
    let creates = AsyncMailbox<CreateTerminalRequest>()
    /// The labels of each lookup, once its answer is decided.
    let lookups = AsyncMailbox<[String: String]>()
    private let lock = NSLock()
    private var answers: [Answer]
    private var running: [TerminalInfo] = []
    private var lookupError: GatewayCallError?
    private var createTotal = 0
    private var info: ServerInfo?
    private var remembered: [String: TerminalInfo] = [:]
    private var lateBodies: [CreateTerminalRequest] = []
    private var made = 0
    private var holdsNextLookup = false
    private let releasedLookup = AsyncMailbox<Bool>()
    /// `awaitConnected` was called and is held.
    let connectHeld = AsyncMailbox<Bool>()
    private var holdsNextConnect = false
    private let releasedConnect = AsyncMailbox<Bool>()
    /// `info` was asked for and is held.
    let infoHeld = AsyncMailbox<Bool>()
    private var holdsNextInfo = false
    private let releasedInfo = AsyncMailbox<Bool>()
    private var knownInstance: String?
    private let held: AsyncStream<Answer>
    private let holding: AsyncStream<Answer>.Continuation

    init(_ answers: [Answer] = []) {
        self.answers = answers
        (held, holding) = AsyncStream.makeStream()
    }

    /// How many terminals it ever started.
    var madeCount: Int { lock.withLock { made } }

    /// Offers `terminals.createOnce`, through a helper that passes the ids on.
    func offerCreateOnce(instanceID: String? = "start1") {
        inner.setStatus(Self.helper(passesCreateIDs: true))
        lock.withLock { info = ServerInfo(name: "gordon", serverVersion: "0.4.1", keyHash: RemoteTerminalBridgeFixtures.server.pin, capabilities: [ServerCapability.terminalsCreateOnce, ServerCapability.streamIfUncontrolled], instanceID: instanceID) }
    }

    static func helper(passesCreateIDs: Bool) -> GatewayClient.Status {
        .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey, readsRawOutput: true, passesCreateIDs: passesCreateIDs))
    }

    func change(_ body: (inout ServerInfo) -> Void) { lock.withLock { if info != nil { body(&info!) } } }
    /// Its answers are forgotten; its terminals stay.
    func forgetAnswers() { lock.withLock { remembered = [:] } }
    /// A create without an answer begins only now.
    func finishLate() {
        lock.withLock { for body in lateBodies { _ = makeLocked(body) }; lateBodies = [] }
    }
    func update(_ id: String, _ change: (inout TerminalInfo) -> Void) {
        lock.withLock { if let index = running.firstIndex(where: { $0.id == id }) { change(&running[index]) } }
    }

    private func makeLocked(_ body: CreateTerminalRequest) -> TerminalInfo {
        let knows = info?.offers(ServerCapability.terminalsCreateOnce) == true
        if knows, let id = body.requestID, let first = remembered[id] { return first }
        made += 1
        let info = RemoteTerminalBridgeTests.slotInfo("new\(made)", labels: body.labels)
        running.append(info)
        if knows, let id = body.requestID { remembered[id] = info }
        return info
    }

    var createCount: Int { lock.withLock { createTotal } }
    func serve(_ list: [TerminalInfo]) { lock.withLock { running = list } }
    func failLookups(_ error: GatewayCallError?) { lock.withLock { lookupError = error } }
    /// The next lookup's answer is decided at once, and arrives only after
    /// `releaseLookup`.
    func holdNextLookup() { lock.withLock { holdsNextLookup = true } }
    func releaseLookup() { releasedLookup.put(true) }
    /// The next `awaitConnected` answers only after `releaseConnect`.
    func holdNextConnect() { lock.withLock { holdsNextConnect = true } }
    func releaseConnect() { releasedConnect.put(true) }
    /// The next `info` is answered only after `releaseInfo`, with what the
    /// server says then.
    func holdNextInfo() { lock.withLock { holdsNextInfo = true } }
    func releaseInfo() { releasedInfo.put(true) }
    /// The start that an `info` from before named.
    func knowsInstance(_ id: String?) { lock.withLock { knownInstance = id } }
    func lastInstanceID(pin: String) -> String? { lock.withLock { knownInstance } }
    func answerHeld(_ answer: Answer) { holding.yield(answer) }

    func awaitConnected() async -> GatewayClient.Status {
        let isHeld = lock.withLock {
            defer { holdsNextConnect = false }
            return holdsNextConnect
        }
        if isHeld {
            connectHeld.put(true)
            _ = await releasedConnect.next()
        }
        return await inner.awaitConnected()
    }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        inner.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        switch call {
        case .device:
            return .device(DeviceInfo(deviceName: "Batty", keyHash: RemoteTerminalBridgeTests.myKey, permissions: ["controlOwn", "observeOthers"]))
        case .terminals(_, let labels):
            let (list, error, isHeld) = lock.withLock {
                defer { holdsNextLookup = false }
                return (running.filter { info in labels.allSatisfy { info.labels[$0.key] == $0.value } }, lookupError, holdsNextLookup)
            }
            lookups.put(labels)
            if isHeld { _ = await releasedLookup.next() }
            if let error { throw error }
            return .terminals(list)
        case .create(_, let body):
            var answer = lock.withLock { () -> Answer in
                createTotal += 1
                return answers.isEmpty ? .make(nil) : answers.removeFirst()
            }
            creates.put(body)
            if case .hold = answer {
                var next: Answer?
                for await given in held {
                    next = given
                    break
                }
                guard let next else { throw .gatewayUnavailable(reason: "cancelled") }
                answer = next
            }
            switch answer {
            case .make(let usage):
                return .created(lock.withLock { makeLocked(body) }, usage: usage)
            case .lose:
                _ = lock.withLock { makeLocked(body) }
                throw RemoteSlotCreateFixtures.noAnswer
            case .late:
                lock.withLock { lateBodies.append(body) }
                throw RemoteSlotCreateFixtures.noAnswer
            case .refuse(let error): throw error
            case .hold: throw .other("held twice")
            }
        case .info:
            let isHeld = lock.withLock {
                defer { holdsNextInfo = false }
                return holdsNextInfo
            }
            if isHeld {
                infoHeld.put(true)
                _ = await releasedInfo.next()
            }
            let (info, error) = lock.withLock { (info, lookupError) }
            if let error { throw error }
            return info.map { .info($0) } ?? .done
        default:
            return .done
        }
    }
}

/// Counts what became of the creates sent through the real gateway client.
private nonisolated final class CreateCountingChannel: RemoteGatewayChannel, @unchecked Sendable {
    let client: GatewayClient
    private let lock = NSLock()
    private var made = 0, failed = 0

    init(_ client: GatewayClient) { self.client = client }

    var counts: [Int] { lock.withLock { [made, failed] } }

    func awaitConnected() async -> GatewayClient.Status { await client.awaitConnected() }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        client.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        guard case .create = call else { return try await client.call(call) }
        do throws(GatewayCallError) {
            let reply = try await client.call(call)
            lock.withLock { made += 1 }
            return reply
        } catch {
            lock.withLock { failed += 1 }
            throw error
        }
    }
}

/// A bridge sends its states without its lock, so an older one can arrive after
/// a newer one. Passes them on as `RemoteTabModel` applies them: without those.
private nonisolated final class NewestStates: @unchecked Sendable {
    let states = AsyncMailbox<RemoteTerminalSnapshot>()
    private let lock = NSLock()
    private var newest: UInt64 = 0

    func receive(_ snapshot: RemoteTerminalSnapshot) {
        lock.withLock {
            guard snapshot.sequence > newest else { return }
            newest = snapshot.sequence
            states.put(snapshot)
        }
    }
}

/// Tabs that share one registry, and with it the line for each server.
nonisolated final class RemoteCreateWaitHarness: @unchecked Sendable {
    /// Runs the pauses between creates; each Tab has a clock of its own.
    let clock: TestClock
    let controls: RemoteControlRegistry
    let channel: any RemoteGatewayChannel
    let server: RemoteServerRef

    init(_ channel: any RemoteGatewayChannel, server: RemoteServerRef = RemoteTerminalBridgeFixtures.server, clock: TestClock = TestClock()) {
        self.clock = clock
        self.channel = channel
        self.server = server
        controls = RemoteControlRegistry(clock: clock)
    }

    static func slot(_ pane: Int = 0) -> RemoteTerminalRequest {
        .projectSlot(ProjectSlotRequest(projectID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, paneIndex: pane, tabIndex: 0, workingDirectory: nil))
    }

    static let byHand = RemoteTerminalRequest.create(workingDirectory: "~", command: nil, labels: [:])

    final class Tab: @unchecked Sendable {
        let id = UUID()
        let clock = TestClock()
        let states: AsyncMailbox<RemoteTerminalSnapshot>
        let bridge: RemoteTerminalBridge

        fileprivate init(_ harness: RemoteCreateWaitHarness, _ request: RemoteTerminalRequest) {
            let newest = NewestStates()
            states = newest.states
            bridge = RemoteTerminalBridge(tabID: id, server: harness.server, request: request, channel: harness.channel, clock: clock, controls: harness.controls, clientName: "batty") { newest.receive($0) }
            bridge.setSink(RecordingRemoteSink())
        }

        func start() {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        }

        /// The next wait it is told of; nil if it stops instead.
        func waiting() async -> RemoteCreateWait? {
            await states.next { $0.createWait != nil || $0.connection.isStopped }?.createWait
        }

        /// Its terminal's first snapshot; nil if it stops instead.
        func obtained() async -> RemoteTerminalSnapshot? {
            let next = await states.next { $0.terminalID != nil || $0.connection.isStopped }
            return next?.terminalID == nil ? nil : next
        }

        func stopped() async -> RemoteTerminalSnapshot? {
            await states.next { $0.terminalID != nil || $0.connection.isStopped }
        }
    }

    func tab(_ request: RemoteTerminalRequest = slot()) -> Tab {
        let tab = Tab(self, request)
        tab.start()
        return tab
    }

    /// Lets the server's pause of `seconds` pass.
    func pass(_ seconds: Int) async throws {
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(seconds)) == 1)
    }
}

private nonisolated extension RemoteConnectionState {
    var isStopped: Bool { if case .stopped = self { true } else { false } }
}

/// A server that allows no new terminal yet (#1224).
nonisolated struct RemoteCreateWaitTests {
    typealias Harness = RemoteCreateWaitHarness
    typealias Fixtures = RemoteTerminalBridgeTests

    static func usage(remaining: Int, refill: Int = 10) -> TerminalUsage { RemoteCreateQueueTests.usage(remaining: remaining, refill: refill) }
    static func rateLimited(_ seconds: Int) -> GatewayCallError {
        .belfry(.limit(.rateLimited(retryAfterSeconds: seconds, usage: usage(remaining: 0, refill: seconds))))
    }
    static let restarting = GatewayCallError.belfry(.http(status: 409, message: "server restarting"))
    static let tooMany = GatewayCallError.belfry(.limit(.terminalLimit(limit: 64, active: 64, scope: .device, usage: usage(remaining: 3))))
    static let atCapacity = GatewayCallError.belfry(.limit(.atCapacity))
    static let recentSignIn = GatewayCallError.belfry(.unauthorized(GatewayAuthChallenge(error: "insufficient_user_authentication", description: nil, maxAge: 600)))
    static let noAnswer = RemoteSlotCreateFixtures.noAnswer

    private func wait(_ seconds: Int, _ reason: RemoteCreateWait.Reason = .rate) -> RemoteCreateWait { RemoteCreateWait(reason: reason, seconds: seconds) }

    // MARK: - A real server

    /// Runs `body` with a server that allows 3 creates at once and 6 a
    /// minute, by the clock its Tabs wait on too.
    private func withServer(_ body: (Harness, EndToEndHarness, CreateCountingChannel) async throws -> Void) async throws {
        let clock = TestClock(now: EndToEndHarness.now)
        let server = try await EndToEndHarness(limiterNow: { clock.now })
        let channel = CreateCountingChannel(server.client)
        let harness = Harness(channel, server: RemoteServerRef(pin: server.target.pin, name: "loopback"), clock: clock)
        do {
            try await body(harness, server, channel)
        } catch {
            await server.shutdown()
            throw error
        }
        await server.shutdown()
    }

    private func isLive(_ tab: Harness.Tab) async -> Bool {
        guard case .live? = await tab.states.next(where: { snapshot in
            if case .live = snapshot.connection { true } else { snapshot.connection.isStopped }
        })?.connection else { return false }
        return true
    }

    @Test func aProjectWithFourPanesStartsAllOfThem() async throws {
        try await withServer { harness, server, channel in
            var tabs: [Harness.Tab] = []
            defer { tabs.forEach { $0.bridge.close() } }
            for index in 0..<3 {
                let tab = harness.tab(Harness.slot(index))
                tabs.append(tab)
                try #require(await isLive(tab))
            }
            let fourth = harness.tab(Harness.slot(3))
            tabs.append(fourth)
            let told = await fourth.waiting()
            try #require(told == wait(10))
            try await harness.pass(10)
            #expect(await isLive(fourth))
            #expect(channel.counts == [4, 0])
            #expect(await server.provider.terminals().count == 4)
        }
    }

    @Test func eightPanesGetTheirTerminalsAsTheRateAllows() async throws {
        try await withServer { harness, server, channel in
            let tabs = (0..<8).map { harness.tab(Harness.slot($0)) }
            defer { tabs.forEach { $0.bridge.close() } }
            for tab in tabs {
                let first = await tab.states.next { $0.terminalID != nil || $0.createWait != nil || $0.connection.isStopped }
                try #require(first?.connection.isStopped == false)
            }
            for count in 4...8 {
                try await harness.pass(10)
                // The next pause starts with that terminal.
                try #require(await harness.clock.waitForSleepers(1))
                #expect(channel.counts == [count, 0])
            }
            for tab in tabs { #expect(await isLive(tab)) }
            let labels = await server.provider.terminals().compactMap { $0.labels[ProjectSlotRequest.slotLabel] }
            #expect(labels.sorted() == (0..<8).map { "\($0).0" })
        }
    }

    // MARK: - What the server says

    @Test func aServerWithoutUsageIsWaitedForAfterItsRefusal() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(7))])
        let harness = Harness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        let told = await tab.waiting()
        try #require(told == wait(7))
        #expect(tab.bridge.snapshot.connection == .reconnecting(attempt: 0))
        #expect(tab.bridge.snapshot.slotResolution == nil)
        try await harness.pass(7)
        let snapshot = try #require(await tab.obtained())
        #expect(snapshot.createWait == nil)
        #expect(snapshot.slotResolution == .created)
        #expect(server.createCount == 2)
        #expect(server.lookups.buffered.count == 2, "it looks again before it creates")
    }

    @Test func aSlotWaitsAsLongAsTheServerSays() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(37))])
        let harness = Harness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        let told = await tab.waiting()
        try #require(told == wait(37))
        try #require(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(36)) == 0)
        #expect(server.createCount == 1)
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    @Test func aCreateRefusedWhileTheServerRestartsIsTriedAgain() async throws {
        let server = ScriptedCreateServer([.refuse(Self.restarting), .refuse(Self.restarting)])
        let harness = Harness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        for seconds in [1, 2] {
            let told = await tab.waiting()
            try #require(told == wait(seconds, .restarting))
            try await harness.pass(seconds)
        }
        #expect(await tab.obtained()?.slotResolution == .created)
        #expect(server.createCount == 3)
    }

    static let notListening = RemoteSlotCreateTests.refusedConnection

    /// The old server is gone and the new one doesn't listen yet.
    @Test func aNewRemoteTerminalWaitsUntilTheNewServerListens() async throws {
        let server = ScriptedCreateServer([.refuse(Self.restarting), .refuse(Self.notListening), .refuse(Self.notListening)])
        let harness = Harness(server)
        let tab = harness.tab(Harness.byHand)
        defer { tab.bridge.close() }
        for seconds in [1, 2, 4] {
            let told = await tab.waiting()
            try #require(told == wait(seconds, .restarting))
            try await harness.pass(seconds)
        }
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 4)
    }

    /// It may have started one, or no restart was announced.
    @Test(arguments: [[restarting, noAnswer], [rateLimited(1), notListening], [notListening]])
    func aNewRemoteTerminalWithoutAnAnswerStillStops(_ errors: [GatewayCallError]) async throws {
        let server = ScriptedCreateServer(errors.map { .refuse($0) })
        let harness = Harness(server)
        let tab = harness.tab(Harness.byHand)
        defer { tab.bridge.close() }
        if errors.count > 1 {
            let told = await tab.waiting()
            try #require(told?.seconds == 1)
            try await harness.pass(1)
        }
        let last = try #require(errors.last)
        if last == Self.noAnswer {
            // It looks once for the terminal it may have started.
            try #require(await tab.clock.waitForSleepers(1))
            await tab.clock.advance(by: .seconds(1))
        }
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(last)))
        #expect(server.createCount == errors.count)
    }

    @Test func aNewRemoteTerminalWaitsToo() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        let tab = harness.tab(Harness.byHand)
        defer { tab.bridge.close() }
        let told = await tab.waiting()
        try #require(told == wait(10))
        try await harness.pass(10)
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    @Test func aWaitingNewRemoteTerminalSurvivesANetworkChange() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        let tab = harness.tab(Harness.byHand)
        defer { tab.bridge.close() }
        let told = await tab.waiting()
        try #require(told == wait(10))
        tab.bridge.networkUnavailable()
        #expect(tab.bridge.snapshot.connection == .unreachable)
        #expect(tab.bridge.snapshot.createWait == nil)
        tab.bridge.networkAvailable(trigger: .network)
        let toldAgain = await tab.waiting()
        try #require(toldAgain == wait(10))
        try await harness.pass(10)
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    /// The network went away during the create, and the server's refusal
    /// arrived all the same.
    @Test(arguments: [RemoteCreateWaitHarness.byHand, RemoteCreateWaitHarness.slot()])
    func aRefusalWhileOfflineWaitsForTheNetwork(_ request: RemoteTerminalRequest) async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = Harness(server)
        let tab = harness.tab(request)
        defer { tab.bridge.close() }
        _ = try #require(await server.creates.next())
        tab.bridge.networkUnavailable()
        server.answerHeld(.refuse(Self.rateLimited(10)))
        let parked = await tab.states.next { $0.connection != .connecting }?.connection
        try #require(parked == .unreachable)
        tab.bridge.networkAvailable(trigger: .network)
        let told = await tab.waiting()
        try #require(told == wait(10))
        try await harness.pass(10)
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    // MARK: - What waiting doesn't help

    @Test(arguments: [tooMany, atCapacity], [RemoteCreateWaitHarness.slot(), RemoteCreateWaitHarness.byHand])
    func tooManyRunningTerminalsStopsAndOffersTryAgain(_ error: GatewayCallError, _ request: RemoteTerminalRequest) async throws {
        try await expectStopsWithTryAgain(error, request)
    }

    /// #1233: Belfry checks the sign-in before it starts anything.
    @Test(arguments: [RemoteCreateWaitHarness.slot(), RemoteCreateWaitHarness.byHand])
    func aCreateThatNeedsASignInStopsAndOffersTryAgain(_ request: RemoteTerminalRequest) async throws {
        try await expectStopsWithTryAgain(Self.recentSignIn, request)
        let needed = GatewaySignInNeeded(account: TestOIDCIssuer.account, serverName: "gordon", recent: true, appUnavailable: false)
        try await expectStopsWithTryAgain(.signInRequired(needed), request)
    }

    private func expectStopsWithTryAgain(_ error: GatewayCallError, _ request: RemoteTerminalRequest) async throws {
        let server = ScriptedCreateServer([.refuse(error)])
        let harness = Harness(server)
        let tab = harness.tab(request)
        defer { tab.bridge.close() }
        let state = await tab.stopped()?.connection
        #expect(state == .stopped(.createFailed(error)))
        #expect(RemoteTabControl.canRetry(.stopped(.createFailed(error))))
        tab.bridge.networkAvailable(trigger: .network)
        #expect(tab.bridge.snapshot.connection == .stopped(.createFailed(error)))
        #expect(harness.clock.pendingCount == 0)
        #expect(server.createCount == 1)
        tab.bridge.retryNow()
        try #require(tab.bridge.snapshot.connection == .reconnecting(attempt: 0))
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    @Test func aRefusedFolderStillStops() async throws {
        let error = GatewayCallError.belfry(.http(status: 400, message: "working directory not found"))
        let server = ScriptedCreateServer([.refuse(error)])
        let harness = Harness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        #expect(await tab.stopped()?.connection == .stopped(.createFailed(error)))
        #expect(!RemoteTabControl.canRetry(.stopped(.createFailed(error))))
        tab.bridge.retryNow()
        #expect(tab.bridge.snapshot.connection == .stopped(.createFailed(error)))
        // The line goes on.
        let next = harness.tab(Harness.slot(1))
        defer { next.bridge.close() }
        #expect(await next.obtained() != nil)
        #expect(server.createCount == 2)
    }

    @Test func aRefusedCreateIsNeverReportedAsCreated() async throws {
        let server = ScriptedCreateServer([.refuse(.belfry(.http(status: 403, message: "not permitted")))])
        let tab = Harness(server).tab()
        defer { tab.bridge.close() }
        let snapshot = try #require(await tab.stopped())
        #expect(snapshot.connection.isStopped)
        #expect(snapshot.slotResolution == nil)
    }

    // MARK: - Meanwhile

    @Test func aTerminalStartedElsewhereMeanwhileIsObservedAndNothingIsTyped() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        defer { tab.bridge.close() }
        let told = await tab.waiting()
        try #require(told == wait(10))
        server.serve([Fixtures.slotInfo("theirs", creatorKey: "ffee")])
        try await harness.pass(10)
        let snapshot = try #require(await tab.obtained())
        #expect(snapshot.terminalID == "theirs")
        #expect(snapshot.slotResolution == .observing)
        #expect(await server.inner.opens.next()?.role == .observer)
        #expect(server.createCount == 1)
    }

    @Test func theSameSlotTwiceMakesOneTerminal() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = Harness(server)
        let first = harness.tab()
        _ = await server.lookups.next()
        _ = try #require(await server.creates.next())
        let second = harness.tab()
        defer { [first, second].forEach { $0.bridge.close() } }
        // It sees no terminal yet.
        _ = try #require(await server.lookups.next())
        server.answerHeld(.make(nil))
        let made = try #require(await first.obtained())
        let found = try #require(await second.obtained())
        #expect(made.slotResolution == .created)
        #expect(found.terminalID == made.terminalID)
        #expect(found.slotResolution == .observing)
        #expect(server.createCount == 1)
    }

    /// The second Tab's lookup was answered before the first Tab's create,
    /// and arrives once that has ended.
    @Test func aLookupFromBeforeAnotherTabsCreateIsMadeAgain() async throws {
        let server = ScriptedCreateServer()
        let harness = Harness(server)
        server.holdNextLookup()
        let second = harness.tab()
        _ = try #require(await server.lookups.next())
        let first = harness.tab()
        defer { [first, second].forEach { $0.bridge.close() } }
        // It attaches after its turn has ended.
        let open = try #require(await server.inner.opens.next())
        server.releaseLookup()
        let found = try #require(await second.obtained())
        #expect(found.terminalID == open.terminalID)
        #expect(found.slotResolution == .observing)
        #expect(server.createCount == 1)
    }

    /// Runs `steps` on all Tabs at the same time. False if they never end.
    private func together(_ tabs: [Harness.Tab], _ steps: [@Sendable (RemoteTerminalBridge) -> Void]) async -> Bool {
        await awaitBounded {
            await withCheckedContinuation { continuation in
                let group = DispatchGroup()
                // Threads of their own: blocked ones would starve the test's.
                for tab in tabs {
                    DispatchQueue.global().async(group: group) { for step in steps { step(tab.bridge) } }
                }
                group.notify(queue: .global()) { continuation.resume() }
            }
        }
    }

    /// However the network events fall among asking, being told and being
    /// passed over, no Tab is left without its turn.
    @Test func everyTabGetsItsTerminalAfterTheNetworkCameAndWent() async throws {
        for _ in 0..<20 {
            let server = ScriptedCreateServer([.make(Self.usage(remaining: 0, refill: 30))])
            let (harness, maker) = try await paused(server)
            // Not waited for: some are still looking when the events come.
            let tabs = (0..<8).map { harness.tab(Harness.slot(100 + $0)) }
            defer { ([maker] + tabs).forEach { $0.bridge.close() } }
            try #require(await together(tabs, [
                { $0.networkUnavailable() }, { $0.networkAvailable(trigger: .network) }, { $0.networkUnavailable() }, { $0.networkAvailable(trigger: .wake) },
            ]))
            try await harness.pass(30)
            for tab in tabs { try #require(await tab.obtained() != nil) }
            #expect(server.createCount == 9)
        }
    }

    /// The network goes away, and may be back, before the Tab is told that it
    /// has to wait.
    @Test(arguments: [false, true])
    func aNetworkChangeBeforeTheTabIsToldLosesNothing(backBeforeToldToWait: Bool) async throws {
        let server = ScriptedCreateServer([.make(Self.usage(remaining: 0, refill: 30))])
        let (harness, maker) = try await paused(server)
        _ = await server.lookups.next()
        server.holdNextLookup()
        let tab = harness.tab(Harness.slot(0))
        defer { [maker, tab].forEach { $0.bridge.close() } }
        _ = try #require(await server.lookups.next())
        tab.bridge.networkUnavailable()
        #expect(tab.bridge.snapshot.connection == .connecting)
        if backBeforeToldToWait { tab.bridge.networkAvailable(trigger: .network) }
        server.releaseLookup()
        if !backBeforeToldToWait {
            let parked = await tab.states.next { $0.connection != .connecting }?.connection
            try #require(parked == .unreachable)
            tab.bridge.networkAvailable(trigger: .network)
        }
        let told = await tab.waiting()
        try #require(told == wait(30))
        try await harness.pass(30)
        #expect(await tab.obtained() != nil)
        #expect(server.createCount == 2)
    }

    /// Each step cancels asks under the bridges' own locks, which moves the
    /// other Tabs up.
    @Test func manyWaitingTabsGoOfflineComeBackAndCloseTogether() async throws {
        let (harness, maker) = try await paused(ScriptedCreateServer([.make(Self.usage(remaining: 0, refill: 30))]))
        defer { maker.bridge.close() }
        for _ in 0..<20 {
            // Not the maker's slot, whose terminal a Tab would find at once.
            let tabs = (0..<16).map { harness.tab(Harness.slot(100 + $0)) }
            for tab in tabs { try #require(await tab.waiting() != nil) }
            let steps: [@Sendable (RemoteTerminalBridge) -> Void] = [
                { $0.networkUnavailable() }, { $0.networkAvailable(trigger: .network) }, { $0.networkAvailable(trigger: .wake) }, { $0.close() },
            ]
            let finished = await together(tabs, steps)
            try #require(finished)
            #expect(harness.controls.creates.waitingForTesting(pin: harness.server.pin).isEmpty)
        }
    }

    /// A Tab made a terminal, and the server allows the next in 30 seconds.
    private func paused(_ server: ScriptedCreateServer) async throws -> (Harness, Harness.Tab) {
        let harness = Harness(server)
        let maker = harness.tab(Harness.slot(9))
        try #require(await maker.obtained() != nil)
        try #require(await harness.clock.waitForSleepers(1))
        return (harness, maker)
    }

    @Test func aNetworkChangeWhileWaitingKeepsThePlace() async throws {
        let (harness, maker) = try await paused(ScriptedCreateServer([.make(Self.usage(remaining: 0, refill: 30))]))
        let first = harness.tab(Harness.slot(0))
        #expect(await first.waiting() == wait(30))
        let second = harness.tab(Harness.slot(1))
        #expect(await second.waiting() == wait(40))
        #expect(second.states.buffered.isEmpty)
        defer { [maker, first, second].forEach { $0.bridge.close() } }
        first.bridge.networkAvailable(trigger: .network)
        #expect(first.bridge.snapshot.createWait == wait(30), "the strip stays as it is")
        // Told again once the first Tab is back in front of it.
        #expect(await second.states.next { $0.createWait == wait(40) } != nil)
        #expect(harness.controls.creates.waitingForTesting(pin: harness.server.pin) == [first.id, second.id])
    }

    /// The network was just back, but the server has answered since then.
    @Test func aLostLookupAfterTheWaitDoesNotPark() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        server.inner.setStatus(RemoteSlotCreateTests.unavailable)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        tab.bridge.networkUnavailable()
        #expect(await tab.states.next { $0.connection == .unreachable } != nil)
        server.inner.setStatus(RemoteSlotCreateTests.connected)
        tab.bridge.networkAvailable(trigger: .wake)
        let told = await tab.waiting()
        try #require(told == wait(10))
        server.failLookups(Self.noAnswer)
        try await harness.pass(10)
        let next = await tab.states.next { $0.createWait == nil }
        #expect(next?.connection == .reconnecting(attempt: 1))
        #expect(server.createCount == 1)
        server.failLookups(nil)
        try #require(await tab.clock.waitForSleepers(1))
        await tab.clock.advance(by: .seconds(1))
        #expect(await tab.obtained() != nil)
    }

    @Test func closingAWaitingTabSendsNothing() async throws {
        let server = ScriptedCreateServer([.make(Self.usage(remaining: 0, refill: 30))])
        let (harness, maker) = try await paused(server)
        let closing = harness.tab(Harness.slot(0))
        #expect(await closing.waiting() == wait(30))
        let next = harness.tab(Harness.slot(1))
        defer { [maker, next].forEach { $0.bridge.close() } }
        #expect(await next.waiting() == wait(40))
        closing.bridge.close()
        #expect(await next.waiting() == wait(30))
        try await harness.pass(30)
        #expect(await next.obtained() != nil)
        let slots = server.creates.buffered.compactMap { $0.labels[ProjectSlotRequest.slotLabel] }
        #expect(slots == ["9.0", "1.0"])
    }

    /// Not at once: the next Tab may be for the same slot, whose terminal
    /// the server doesn't list yet.
    @Test(arguments: [false, true])
    func closingTheTabWhoseTurnItIsLetsTheNextOneGoOnceItIsAnswered(answered: Bool) async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = Harness(server)
        let first = harness.tab(Harness.slot(0))
        _ = try #require(await server.creates.next())
        let second = harness.tab(Harness.slot(1))
        defer { second.bridge.close() }
        let create = try #require(first.bridge.pendingAttach)
        first.bridge.close()
        #expect(!create.isCancelled)
        #expect(harness.controls.creates.holderForTesting(pin: harness.server.pin) == first.id)
        server.answerHeld(answered ? .make(nil) : .refuse(Self.noAnswer))
        try #require(await awaitBounded { await create.value })
        try #require(harness.controls.creates.holderForTesting(pin: harness.server.pin) != first.id)
        #expect(await second.obtained()?.slotResolution == .created)
        #expect(server.createCount == 2)
    }

    /// Nothing else looks for the terminal of a New Remote Terminal, so a
    /// create that hangs holds up nobody once its Tab is closed.
    @Test func closingANewRemoteTerminalDuringItsCreateLetsTheNextOneGoAtOnce() async throws {
        let server = ScriptedCreateServer([.hold])
        let harness = Harness(server)
        let first = harness.tab(Harness.byHand)
        _ = try #require(await server.creates.next())
        let create = try #require(first.bridge.pendingAttach)
        let second = harness.tab(Harness.byHand)
        defer { second.bridge.close() }
        first.bridge.close()
        #expect(await second.obtained()?.terminalID != nil)
        #expect(server.createCount == 2)
        // The late answer ends no other Tab's turn.
        let third = harness.tab(Harness.byHand)
        defer { third.bridge.close() }
        server.answerHeld(.refuse(Self.noAnswer))
        try #require(await awaitBounded { await create.value })
        #expect(await third.obtained()?.terminalID != nil)
        #expect(server.createCount == 3)
    }

    @Test func aRefusalAfterALostCreateKeepsTheLostOneInMind() async throws {
        let server = ScriptedCreateServer([.refuse(Self.noAnswer), .refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        let tab = harness.tab(.projectSlot(Fixtures.slot))
        defer { tab.bridge.close() }
        #expect(await tab.states.next { $0.connection == .reconnecting(attempt: 1) } != nil)
        try #require(await tab.clock.waitForSleepers(1))
        await tab.clock.advance(by: .seconds(1))
        let told = await tab.waiting()
        try #require(told == wait(10))
        // For another Tab, a terminal with these labels may still be this one's.
        let mayBeThisTabs = harness.controls.decidingFound(pin: harness.server.pin, terminalID: "another", labels: Fixtures.slot.labels, folder: nil, tabID: UUID(), for: tab.bridge) { _, othersMade, _, _ in othersMade }
        #expect(mayBeThisTabs)
        server.serve([Fixtures.slotInfo("lost")])
        try await harness.pass(10)
        let snapshot = try #require(await tab.obtained())
        #expect(snapshot.terminalID == "lost")
        #expect(snapshot.slotResolution == .created)
        #expect(server.createCount == 2)
    }

    @Test func aRenameSentWithARefusedCreateIsSentAgain() async throws {
        let server = ScriptedCreateServer([.refuse(Self.rateLimited(10))])
        let harness = Harness(server)
        let tab = Harness.Tab.unstarted(harness)
        defer { tab.bridge.close() }
        tab.bridge.commitDescription("Logs")
        tab.start()
        let told = await tab.waiting()
        try #require(told == wait(10))
        try await harness.pass(10)
        #expect(await tab.obtained() != nil)
        #expect(server.creates.buffered.map(\.description) == ["Logs", "Logs"])
    }
}

private nonisolated extension RemoteCreateWaitHarness.Tab {
    static func unstarted(_ harness: RemoteCreateWaitHarness) -> RemoteCreateWaitHarness.Tab {
        RemoteCreateWaitHarness.Tab(harness, RemoteCreateWaitHarness.slot())
    }
}

/// The startup command of a Project's Tab whose terminal comes later.
@MainActor
struct RemoteCreateWaitStartupTests {
    private final class Sink: TerminalInputSink {
        let events = AsyncMailbox<String>()

        func paste(text: String) -> Bool {
            events.put(text)
            return true
        }

        func pressReturn() -> Bool {
            events.put("return")
            return true
        }
    }

    /// Opens a Project with one Tab and a startup command. `tab` stands in
    /// for that Tab's bridge; its states are applied to the Tab in order.
    private func open(_ f: RemoteProjectFixture, _ tab: RemoteCreateWaitHarness.Tab) throws -> (RemoteTabModel, Sink) {
        let sink = Sink()
        f.store.startupInputSinkFactory = { _ in sink }
        f.store.startupReadinessClock = TestClock()
        let session = try f.open()
        let remote = try #require(session.tree.allPanes.first?.tabs.first?.remote)
        f.store.armStartupCommands(of: f.project, in: session)
        return (remote, sink)
    }

    private func apply(_ tab: RemoteCreateWaitHarness.Tab, to remote: RemoteTabModel, until done: @escaping @Sendable (RemoteTerminalSnapshot) -> Bool) async throws -> RemoteTerminalSnapshot {
        while true {
            let next = try #require(await tab.states.next())
            remote.apply(next)
            if done(next) { return next }
        }
    }

    /// Attaches to the terminal the Tab got, whose shell is in a folder now.
    private func goLive(_ tab: RemoteCreateWaitHarness.Tab, _ server: ScriptedCreateServer, _ remote: RemoteTabModel) async throws {
        let open = try #require(await server.inner.opens.next())
        open.events(.frame(.replayEnd))
        open.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/srv/repo"))))
        _ = try await apply(tab, to: remote) { $0.metadata?.workingDirectory == "/srv/repo" }
    }

    @Test func aWaitingSlotTypesItsStartupCommandOnce() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let server = ScriptedCreateServer([.refuse(RemoteCreateWaitTests.rateLimited(10))])
        let harness = RemoteCreateWaitHarness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        let (remote, sink) = try open(f, tab)
        let first = try await apply(tab, to: remote) { $0.createWait != nil || $0.connection.isStopped }
        try #require(first.createWait != nil)
        #expect(sink.events.buffered.isEmpty)
        try await harness.pass(10)
        _ = try await apply(tab, to: remote) { $0.terminalID != nil }
        try await goLive(tab, server, remote)
        #expect(await sink.events.next() == "make")
        #expect(await sink.events.next() == "return")
        // A drop and a reconnect don't type it again.
        remote.apply(RemoteTerminalSnapshot(terminalID: "new2", connection: .reconnecting(attempt: 1), slotResolution: .created))
        remote.apply(RemoteTerminalSnapshot(terminalID: "new2", connection: .live(.controller), metadata: TerminalMetadata(workingDirectory: "/srv"), slotResolution: .created))
        #expect(sink.events.buffered.isEmpty)
    }

    @Test(arguments: [RemoteCreateWaitTests.tooMany, RemoteCreateWaitTests.recentSignIn])
    func aStartupCommandIsTypedAfterTryAgain(_ error: GatewayCallError) async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let server = ScriptedCreateServer([.refuse(error)])
        let harness = RemoteCreateWaitHarness(server)
        let tab = harness.tab()
        defer { tab.bridge.close() }
        let (remote, sink) = try open(f, tab)
        _ = try await apply(tab, to: remote) { $0.connection.isStopped }
        #expect(remote.canRetry)
        tab.bridge.retryNow()
        try #require(tab.bridge.snapshot.connection == .reconnecting(attempt: 0))
        _ = try await apply(tab, to: remote) { $0.terminalID != nil }
        try await goLive(tab, server, remote)
        #expect(await sink.events.next() == "make")
        #expect(await sink.events.next() == "return")
        #expect(sink.events.buffered.isEmpty)
        #expect(server.createCount == 2)
    }

    /// The Project was closed during its create and opened again: its command
    /// ran nowhere yet (#1204).
    @Test func theTerminalOfAClosedTabGetsItsCommandOnce() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let server = ScriptedCreateServer([.hold])
        let harness = RemoteCreateWaitHarness(server)
        let closed = harness.tab()
        _ = try #require(await server.creates.next())
        closed.bridge.close()
        let tab = harness.tab()
        defer { tab.bridge.close() }
        let (remote, sink) = try open(f, tab)
        server.answerHeld(.make(nil))
        let found = try await apply(tab, to: remote) { $0.terminalID != nil || $0.connection.isStopped }
        #expect(found.terminalID == "new1")
        try await goLive(tab, server, remote)
        #expect(await sink.events.next() == "make")
        #expect(await sink.events.next() == "return")
        #expect(sink.events.buffered.isEmpty)
        #expect(server.createCount == 1)
    }

    /// Another Tab, or this Mac before, started it: its program runs.
    @Test func aTerminalFoundAfterTryAgainGetsNoCommand() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let server = ScriptedCreateServer([.refuse(RemoteCreateWaitTests.tooMany)])
        let tab = RemoteCreateWaitHarness(server).tab(.projectSlot(RemoteTerminalBridgeTests.slot))
        defer { tab.bridge.close() }
        let (remote, sink) = try open(f, tab)
        _ = try await apply(tab, to: remote) { $0.connection.isStopped }
        server.serve([RemoteTerminalBridgeTests.slotInfo("mine")])
        tab.bridge.retryNow()
        let found = try await apply(tab, to: remote) { $0.terminalID != nil || $0.connection.isStopped }
        #expect(found.slotResolution == .reconnected)
        try await goLive(tab, server, remote)
        let armed = f.store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs)
            .contains { $0.terminalDelegate.hasPendingStartupCommandForTesting }
        #expect(!armed)
        #expect(sink.events.buffered.isEmpty)
    }
}
