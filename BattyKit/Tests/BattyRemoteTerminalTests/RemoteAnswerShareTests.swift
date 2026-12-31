// RemoteAnswerShareTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Answers a call only when the test says so.
nonisolated final class HeldAnswerChannel: RemoteGatewayChannel, @unchecked Sendable {
    struct Call: Sendable {
        var call: GatewayCall
        fileprivate var continuation: AsyncStream<Result<GatewayReply, GatewayCallError>>.Continuation

        func answer(_ answer: Result<GatewayReply, GatewayCallError>) {
            continuation.yield(answer)
            continuation.finish()
        }
    }

    let inner = FakeRemoteChannel()
    /// The calls, as they come.
    let calls = AsyncMailbox<Call>()
    /// The kinds of those that were given up before they had an answer.
    let givenUp = AsyncMailbox<String>()
    private let lock = NSLock()
    private var kinds: [String] = []

    var counts: [String: Int] { lock.withLock { Dictionary(kinds.map { ($0, 1) }, uniquingKeysWith: +) } }

    func awaitConnected() async -> GatewayClient.Status { await inner.awaitConnected() }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        inner.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        lock.withLock { kinds.append(call.kind) }
        let (stream, continuation) = AsyncStream<Result<GatewayReply, GatewayCallError>>.makeStream()
        calls.put(Call(call: call, continuation: continuation))
        for await answer in stream { return try answer.get() }
        givenUp.put(call.kind)
        throw .gatewayUnavailable(reason: "cancelled")
    }
}

/// The Tabs of a running Project ask their server the same things (#1132).
nonisolated struct RemoteAnswerShareTests {
    typealias Base = RemoteTerminalBridgeFixtures
    typealias Info = RunMemberControlFixtures
    typealias Question = RemoteAnswerShare.Question
    typealias Answer = RemoteAnswerShare.Answer

    private final class World: @unchecked Sendable {
        let clock = TestClock()
        let channel = HeldAnswerChannel()
        let asked = AsyncMailbox<Question>()
        let share: RemoteAnswerShare

        init() {
            share = RemoteAnswerShare(clock: clock)
            let asked = asked
            share.afterAskForTesting = { asked.put($0) }
        }

        /// Asks, and returns once the question waits for its answer or has it.
        func ask(_ question: Question, on pin: String = "aa11") async -> Task<Answer, Never> {
            let task = Task { [share, channel] in await share.answer(to: question, on: GatewayServerTarget(pin: pin), through: channel) }
            #expect(await asked.next() == question)
            return task
        }

        func sent() async throws -> HeldAnswerChannel.Call { try #require(await channel.calls.next()) }
        var waitsUnsent: Bool { channel.calls.buffered.isEmpty }
    }

    private static func list(_ id: String) -> Answer {
        .success(.terminals([TerminalInfo(id: id, title: "", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)]))
    }
    private static let device = Answer.success(.device(Info.device()))
    private static let lost = Answer.failure(RemoteTerminalEndedOutputTests.lost)

    @Test func aListIsNeverOlderThanTheQuestion() async throws {
        let w = World()
        let first = await w.ask(.terminals)
        let sent = try await w.sent()
        // Asked while the first is under way: its answer may be from before.
        let (second, third) = (await w.ask(.terminals), await w.ask(.terminals))
        #expect(w.waitsUnsent)
        sent.answer(Self.list("old"))
        #expect(await first.value == Self.list("old"))
        let next = try await w.sent()
        let late = await w.ask(.terminals)
        next.answer(Self.list("new"))
        #expect(await second.value == Self.list("new"))
        #expect(await third.value == Self.list("new"))
        try await w.sent().answer(Self.list("newest"))
        #expect(await late.value == Self.list("newest"))
        // Nor is one kept for who asks right after it.
        let after = await w.ask(.terminals)
        try await w.sent().answer(Self.list("last"))
        #expect(await after.value == Self.list("last"))
        #expect(w.channel.counts == ["terminals": 4])
    }

    @Test(arguments: [Question.device, .info])
    func whatTheServerChecksAgainMayBeTenSecondsOld(_ question: Question) async throws {
        let w = World()
        let reply = question == .device ? Self.device : Answer.success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11")))
        let first = await w.ask(question)
        let sent = try await w.sent()
        await w.clock.advance(by: .seconds(4))
        let second = await w.ask(question)
        sent.answer(reply)
        #expect(await first.value == reply)
        #expect(await second.value == reply)
        // Its age counts from the sending.
        await w.clock.advance(by: .seconds(5))
        #expect(await w.ask(question).value == reply)
        #expect(w.waitsUnsent)
        await w.clock.advance(by: .seconds(1))
        let again = await w.ask(question)
        try await w.sent().answer(reply)
        #expect(await again.value == reply)
        // After a lost connection another start of the server may answer.
        w.share.connectionLost(pin: "bb22")
        #expect(await w.ask(question).value == reply)
        w.share.connectionLost(pin: "aa11")
        let anew = await w.ask(question)
        let under = try await w.sent()
        // One that was under way then counts as old too.
        w.share.connectionLost(pin: "aa11")
        let last = await w.ask(question)
        under.answer(reply)
        #expect(await anew.value == reply)
        try await w.sent().answer(reply)
        #expect(await last.value == reply)
        #expect(w.waitsUnsent)
    }

    @Test(arguments: [Question.device, .terminals])
    func aFailureIsNotKept(_ question: Question) async throws {
        let w = World()
        let (first, second) = (await w.ask(question), await w.ask(question))
        try await w.sent().answer(Self.lost)
        // All who waited have it, also those whose request wasn't sent yet.
        #expect(await first.value == Self.lost)
        #expect(await second.value == Self.lost)
        #expect(w.waitsUnsent)
        let reply = question == .device ? Self.device : Self.list("t1")
        let third = await w.ask(question)
        try await w.sent().answer(reply)
        #expect(await third.value == reply)
    }

    private static let refusals: [GatewayCallError] = [.notPaired(pin: "aa11"), .belfry(.http(status: 403, message: "not permitted")), .helperTooOld]

    /// The user signed in, or paired this Mac again, while a request from before was on its way:
    /// its refusal would stop a Tab that asked after that for good.
    @Test(arguments: [Question.device, .terminals], Self.refusals)
    func aRefusalIsOnlyForThoseWhoAskedBefore(_ question: Question, refusal: GatewayCallError) async throws {
        let w = World()
        let first = await w.ask(question)
        let sent = try await w.sent()
        let (second, closed, third) = (await w.ask(question), await w.ask(question), await w.ask(question))
        closed.cancel()
        _ = await closed.value
        #expect(w.waitsUnsent)
        sent.answer(.failure(refusal))
        #expect(await first.value == .failure(refusal))
        let reply = question == .device ? Self.device : Self.list("t1")
        try await w.sent().answer(reply)
        #expect(await second.value == reply)
        #expect(await third.value == reply)
        #expect(w.waitsUnsent)
    }

    /// Whoever answers after a failure may allow this Mac something else.
    @Test func aFailureEndsWhatIsKept() async throws {
        let w = World()
        for pin in ["aa11", "bb22"] {
            let first = await w.ask(.device, on: pin)
            try await w.sent().answer(Self.device)
            #expect(await first.value == Self.device)
        }
        let list = await w.ask(.terminals)
        try await w.sent().answer(Self.lost)
        #expect(await list.value == Self.lost)
        #expect(await w.ask(.device, on: "bb22").value == Self.device)
        #expect(w.waitsUnsent)
        let again = await w.ask(.device)
        try await w.sent().answer(Self.device)
        #expect(await again.value == Self.device)
    }

    @Test func anAnswerToSomethingElseIsNotKept() async throws {
        let w = World()
        let first = await w.ask(.device)
        try await w.sent().answer(.success(.done))
        #expect(await first.value == .success(.done))
        let second = await w.ask(.device)
        try await w.sent().answer(Self.device)
        #expect(await second.value == Self.device)
    }

    @Test func oneTabClosingLeavesTheOthersAnswer() async throws {
        let w = World()
        let (closed, other) = (await w.ask(.device), await w.ask(.device))
        let sent = try await w.sent()
        closed.cancel()
        #expect(await closed.value == .failure(.gatewayUnavailable(reason: "cancelled")))
        #expect(w.channel.givenUp.buffered.isEmpty)
        sent.answer(Self.device)
        #expect(await other.value == Self.device)
    }

    /// Nobody waits for the first one, so the next question doesn't either.
    @Test func aRequestThatNobodyWaitsForIsGivenUp() async throws {
        let w = World()
        let closed = await w.ask(.terminals)
        _ = try await w.sent()
        let waiting = await w.ask(.terminals)
        closed.cancel()
        _ = await closed.value
        #expect(await w.channel.givenUp.next() == "terminals")
        try await w.sent().answer(Self.list("t1"))
        #expect(await waiting.value == Self.list("t1"))
        #expect(w.waitsUnsent)
        // One that is cancelled before it asks sends nothing.
        let gate = AsyncMailbox<Bool>()
        let late = Task { [share = w.share, channel = w.channel] in
            _ = await gate.next()
            return await share.answer(to: .device, on: GatewayServerTarget(pin: "aa11"), through: channel)
        }
        late.cancel()
        gate.put(true)
        #expect(await late.value == .failure(.gatewayUnavailable(reason: "cancelled")))
        #expect(w.channel.counts == ["terminals": 2])
    }

    @Test func serversDoNotShare() async throws {
        let w = World()
        let first = await w.ask(.device, on: "aa11")
        let one = try await w.sent()
        let second = await w.ask(.device, on: "bb22")
        let two = try await w.sent()
        #expect([one, two].map { $0.call.target?.pin } == ["aa11", "bb22"])
        two.answer(Self.lost)
        #expect(await second.value == Self.lost)
        one.answer(Self.device)
        #expect(await first.value == Self.device)
        #expect(await w.ask(.device, on: "aa11").value == Self.device)
        #expect(w.waitsUnsent)
    }

    /// A request of the time before can wait at an address that is gone.
    @Test func afterANetworkChangeAnOldRequestIsSentAnew() async throws {
        let w = World()
        let first = await w.ask(.terminals)
        _ = try await w.sent()
        let second = await w.ask(.terminals)
        await w.clock.advance(by: .seconds(3))
        // Each Tab says it.
        for _ in 0..<3 { w.share.networkAvailable() }
        #expect(await w.channel.givenUp.next() == "terminals")
        try await w.sent().answer(Self.list("t1"))
        #expect(await first.value == Self.list("t1"))
        #expect(await second.value == Self.list("t1"))
        #expect(w.channel.counts == ["terminals": 2] && w.waitsUnsent)
    }

    // MARK: - Tabs

    private static func bridge(_ id: String, _ channel: any RemoteGatewayChannel, controls: RemoteControlRegistry?, restored: TerminalRole = .controller) -> RemoteTerminalBridge {
        RemoteTerminalBridge(tabID: UUID(), server: Base.server, request: .runMember(terminalID: id), channel: channel, clock: TestClock(), controls: controls,
                             clientName: BelfryTerminalTags.clientName(for: .beta), restoredRole: restored)
    }

    private static func terminals(_ count: Int, holder: String? = nil) -> [TerminalInfo] {
        (0..<count).map { TerminalInfo(id: "t\($0)", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: holder.map { _ in "Mac" },
                                       controlledBy: holder.map { .device(name: "Mac", keyHash: $0) }, creator: .device(name: "Mac", keyHash: Info.myKey)) }
    }

    /// 20 Tabs that come back at once and all ask at the same moment.
    @Test(arguments: [false, true])
    func whatTwentyTabsAskAtTheSameMoment(isShared: Bool) async throws {
        let channel = HeldAnswerChannel()
        let controls = RemoteControlRegistry(clock: TestClock())
        let asked = AsyncMailbox<Question>()
        controls.answers.afterAskForTesting = { asked.put($0) }
        func answer(_ call: GatewayCall) -> Answer {
            if case .device = call { return Self.device }
            return Base.serving(Self.terminals(20), capabilities: Base.offered)(call)
        }
        let bridges = (0..<20).map { Self.bridge("t\($0)", channel, controls: isShared ? controls : nil) }
        for bridge in bridges {
            bridge.start()
            bridge.handleResize(Base.grid)
        }
        if isShared {
            for (question, requests) in [(Question.device, 1), (.terminals, 2), (.info, 1)] {
                for _ in 0..<20 { #expect(await asked.next() == question) }
                for _ in 0..<requests {
                    let call = try #require(await channel.calls.next())
                    call.answer(answer(call.call))
                }
            }
        } else {
            for _ in 0..<60 {
                let call = try #require(await channel.calls.next())
                call.answer(answer(call.call))
            }
        }
        var opened: [String: FakeRemoteChannel.Open] = [:]
        for _ in 0..<20 {
            let open = try #require(await channel.inner.opens.next())
            opened[open.terminalID] = open
        }
        #expect(opened.count == 20 && opened.values.allSatisfy { $0.role == .controller && $0.ifUncontrolled })
        #expect(channel.counts == (isShared ? ["device": 1, "terminals": 2, "info": 1] : ["device": 20, "terminals": 20, "info": 20]))
        for bridge in bridges { bridge.close() }
    }

    /// The other app of this Mac, whose key the server can't tell from this one's, takes control
    /// while a list is under way. A Tab that asks after that must not go by that list.
    @Test func anOldListNeverTakesControlFromTheOtherApp() async throws {
        let channel = HeldAnswerChannel()
        let controls = RemoteControlRegistry(clock: TestClock())
        let asked = AsyncMailbox<Question>()
        controls.answers.afterAskForTesting = { asked.put($0) }
        let bridges = (0..<2).map { Self.bridge("t\($0)", channel, controls: controls) }
        func start(_ bridge: RemoteTerminalBridge) async {
            bridge.start()
            bridge.handleResize(Base.grid)
            #expect(await asked.next() == .device)
        }
        await start(bridges[0])
        try #require(await channel.calls.next()).answer(Self.device)
        #expect(await asked.next() == .terminals)
        let first = try #require(await channel.calls.next())
        await start(bridges[1])
        #expect(await asked.next() == .terminals)
        first.answer(.success(.terminals(Self.terminals(2))))
        #expect(await asked.next() == .info)
        for _ in 0..<2 {
            let call = try #require(await channel.calls.next())
            if case .info = call.call { call.answer(Base.serving([], capabilities: Base.offered)(call.call)) } else {
                call.answer(.success(.terminals(Self.terminals(2, holder: Info.myKey))))
            }
        }
        var roles: [String: TerminalRole] = [:]
        for _ in 0..<2 {
            let open = try #require(await channel.inner.opens.next())
            roles[open.terminalID] = open.role
        }
        #expect(roles == ["t0": .controller, "t1": .observer])
        for bridge in bridges { bridge.close() }
    }

    /// Only Tabs on a running Project's terminals share; every other one asks for itself, as before.
    @Test func otherRemoteTabsAskForThemselves() async throws {
        let channel = FakeRemoteChannel()
        channel.reply(Base.serving(Self.terminals(2), capabilities: Base.offered))
        let controls = RemoteControlRegistry(clock: TestClock())
        let asked = AsyncMailbox<Question>()
        controls.answers.afterAskForTesting = { asked.put($0) }
        for id in ["t0", "t1"] {
            let bridge = RemoteTerminalBridge(tabID: UUID(), server: Base.server, request: .restore(terminalID: id, savedRole: .controller), channel: channel, clock: TestClock(), controls: controls,
                                              clientName: BelfryTerminalTags.clientName(for: .prod))
            bridge.start()
            bridge.handleResize(Base.grid)
            _ = try #require(await channel.opens.next())
            bridge.close()
        }
        #expect(channel.calls.buffered.map(\.kind) == ["terminals", "info", "terminals", "info"])
        #expect(asked.buffered.isEmpty)
    }
}
