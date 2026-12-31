// HostClientReconnectTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

/// A lost connection to the helper is made again, and its Terminal Sessions
/// attached again, before any Tab ends (#1175).
nonisolated struct HostClientReconnectTests {
    private static let ack = HostMessage.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242))

    /// `received` nil: an older helper, or one that doesn't know.
    private static func info(_ id: UUID, received: UInt64? = nil) -> HostSessionInfo {
        HostSessionInfo(id: id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: .running, inputReceived: received)
    }

    /// Fails an unwrap with a readable error.
    private struct Missing: Error {
        var what: String
    }

    /// The client doesn't hold a transport; in the app its bridge does.
    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var transports: [HostSocketTransport] = []
        func add(_ transport: HostSocketTransport) { lock.withLock { transports.append(transport) } }
    }

    private struct Rig {
        let held = Held()
        let client: HostClient
        let opener: ScriptedOpener
        let clock: TestClock
        let status: AsyncMailbox<HostClient.Status>

        func helper() async throws -> TestFrameClient {
            guard let helper = await opener.helpers.next() else { throw Missing(what: "connection") }
            guard case .hello? = await helper.next() else { throw Missing(what: "hello") }
            return helper
        }

        func connectedHelper() async throws -> TestFrameClient {
            let helper = try await helper()
            helper.send(HostClientReconnectTests.ack)
            guard await status.next(where: { if case .connected = $0 { true } else { false } }) != nil else { throw Missing(what: "connected") }
            return helper
        }

        var isUnavailable: Bool {
            if case .unavailable = client.currentStatus { true } else { false }
        }

        func settle() async {
            await withCheckedContinuation { continuation in client.queue.async { continuation.resume() } }
        }

        /// A Terminal Session that is attached, with its first events read.
        func attached(_ id: UUID, on helper: TestFrameClient) async throws -> (HostSocketTransport, AsyncMailbox<TransportEvent>) {
            let transport = HostSocketTransport(client: client)
            held.add(transport)
            let events = AsyncMailbox<TransportEvent>()
            transport.attach(sessionID: id) { events.put($0) }
            #expect(await helper.next()?.withoutStream == .attach(sessionID: id))
            helper.send(.attached(HostClientReconnectTests.info(id)))
            #expect(await events.next() == .attached)
            return (transport, events)
        }
    }

    private func rig(_ script: [ScriptedOpener.Outcome] = [.connect], recovery: FakeRecovery? = nil) -> Rig {
        let clock = TestClock()
        let opener = ScriptedOpener(script)
        let client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: .standard, recovery: recovery)
        let status = AsyncMailbox<HostClient.Status>()
        client.observeStatus { status.put($0) }
        client.start()
        return Rig(client: client, opener: opener, clock: clock, status: status)
    }

    @Test func aLostConnectionAttachesItsTabsAgain() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let (a, b) = (UUID(), UUID())
        let (_, eventsA) = try await rig.attached(a, on: first)
        let (_, eventsB) = try await rig.attached(b, on: first)
        first.close()

        #expect(await eventsA.next() == .reattaching)
        #expect(await eventsB.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: a))
        #expect(await second.next()?.withoutStream == .attach(sessionID: b))
        second.send(.snapshot(sessionID: a, Data("screen".utf8)))
        second.send(.attached(Self.info(a)))
        second.send(.attached(Self.info(b)))
        #expect(await eventsA.next() == .snapshot(Data("screen".utf8)))
        #expect(await eventsA.next() == .attached)
        #expect(await eventsB.next() == .attached)
        #expect(rig.opener.openCount == 2)
        second.close()
    }

    /// A Tab that listened is shown just as the connection is lost. Two attaches
    /// would bring its screen twice.
    @Test func anAttachDuringAReconnectIsSentOnce() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        let shown = AsyncMailbox<TransportEvent>()
        transport.attach(sessionID: id) { shown.put($0) }
        transport.resize(cols: 100, rows: 30, xpixel: 0, ypixel: 0)
        await rig.settle()
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        #expect(await second.next() == .resize(HostResize(sessionID: id, cols: 100, rows: 30, xpixel: 0, ypixel: 0)))
        second.send(.snapshot(sessionID: id, Data("screen".utf8)))
        second.send(.attached(Self.info(id)))
        #expect(await shown.next() == .snapshot(Data("screen".utf8)))
        #expect(await shown.next() == .attached)
        #expect(events.buffered.isEmpty)
        second.close()
    }

    /// The same once the helper is back and hasn't answered for the Tab yet.
    @Test func anAttachBeforeTheAnswerOfAReconnectIsSentOnce() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        let shown = AsyncMailbox<TransportEvent>()
        transport.attach(sessionID: id) { shown.put($0) }
        transport.resize(cols: 100, rows: 30, xpixel: 0, ypixel: 0)
        #expect(await second.next() == .resize(HostResize(sessionID: id, cols: 100, rows: 30, xpixel: 0, ypixel: 0)))
        second.send(.attached(Self.info(id)))
        #expect(await shown.next() == .attached)
        // Answered: from here on an attach is a new one.
        transport.attach(sessionID: id) { shown.put($0) }
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.close()
    }

    @Test func silenceThenAHelperThatAnswersKeepsTheTabs() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (_, events) = try await rig.attached(id, on: first)
        for beat in 1...4 {
            #expect(await rig.clock.waitForSleepers(1))
            await rig.clock.advance(by: .seconds(5))
            if beat < 4 { #expect(await first.next() == .heartbeat) }
        }
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        first.close()
        second.close()
    }

    @Test func aBadFrameIsALostConnection() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (_, events) = try await rig.attached(id, on: first)
        first.sendRaw(Data(repeating: 0xFF, count: 64))
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        first.close()
        second.close()
    }

    @Test func aCreateWithoutAnAnswerIsSentAgain() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let transport = HostSocketTransport(client: rig.client)
        let events = AsyncMailbox<TransportEvent>()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        guard case .create(let create)? = await first.next() else { throw Missing(what: "create") }
        first.close()
        #expect(await events.next() == .reattaching)

        let second = try await rig.connectedHelper()
        #expect(await second.next() == .create(create))
        #expect(transport.shellPID == nil)
        second.send(.created(sessionID: id, pid: 9))
        second.send(.output(sessionID: id, Data("prompt".utf8)))
        #expect(await events.next() == .output(Data("prompt".utf8)))
        #expect(transport.shellPID == 9)

        // Answered: from now on it is attached, never created.
        second.close()
        let third = try await rig.connectedHelper()
        #expect(await third.next()?.withoutStream == .attach(sessionID: id))
        third.close()
    }

    @Test func keysTypedMeanwhileFollowTheAttach() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        // The limit and the retry delay. The heartbeat's sleeper is gone.
        #expect(await rig.clock.waitForSleepers(2))
        transport.sendInput(Data("l".utf8))
        transport.sendInput(Data("s\r".utf8))
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(await second.next() == .input(sessionID: id, Data("l".utf8)))
        #expect(await second.next() == .input(sessionID: id, Data("s\r".utf8)))
        await rig.settle()
        #expect(events.buffered.isEmpty)
        second.close()
    }

    /// More than the socket takes, so the rest of the paste is still here
    /// when the connection goes. BattyHost has closed the paste by then.
    @Test func aCutPasteIsNotFinishedAfterTheReconnect() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let first = try await rig.connectedHelper()
        let (id, other) = (UUID(), UUID())
        let (transport, events) = try await rig.attached(id, on: first)
        let (otherTransport, otherEvents) = try await rig.attached(other, on: first)
        first.pauseReading()
        transport.sendInput(PasteFixture.bracketed(PasteFixture.text(bytes: 4 * 1024 * 1024)))
        await rig.settle()
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await otherEvents.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        transport.sendInput(Data("typed meanwhile\r".utf8))
        otherTransport.sendInput(Data("other".utf8))
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))

        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        #expect(await second.next()?.withoutStream == .attach(sessionID: other))
        transport.sendInput(Data("before the answer\r".utf8))
        await rig.settle()
        second.send(.attached(Self.info(id)))
        second.send(.attached(Self.info(other)))
        #expect(await events.next() == .attached)
        #expect(await events.next() == .inputLost)
        #expect(await otherEvents.next() == .attached)
        #expect(await second.next() == .input(sessionID: other, Data("other".utf8)))
        transport.sendInput(Data("after".utf8))
        #expect(await second.next() == .input(sessionID: id, Data("after".utf8)))
        await rig.settle()
        #expect(events.buffered.isEmpty)
        #expect(otherEvents.buffered.isEmpty)
        second.close()
    }

    /// The socket took all there was, and the rest of the paste comes only
    /// after the loss.
    @Test func aPasteCutBetweenTwoWritesIsNotFinished() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        let start = Data("\u{1B}[200~rm -rf build".utf8)
        transport.sendInput(start)
        #expect(await first.next() == .input(sessionID: id, start))
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        transport.sendInput(Data("\rmake\r\u{1B}[201~".utf8))
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(await events.next() == .inputLost)
        transport.sendInput(Data("x".utf8))
        #expect(await second.next() == .input(sessionID: id, Data("x".utf8)))
        second.close()
    }

    // MARK: What was typed around the loss (#1272)

    /// Types `sent` before the loss and `held` after it. The helper reads
    /// `sent` off the socket in every case; the test says what it received.
    private func lost(_ rig: Rig, _ id: UUID, sent: [String], held: [String]) async throws -> (HostSocketTransport, AsyncMailbox<TransportEvent>, TestFrameClient) {
        let first = try await rig.connectedHelper()
        let (transport, events) = try await rig.attached(id, on: first)
        for text in sent {
            transport.sendInput(Data(text.utf8))
            #expect(await first.next() == .input(sessionID: id, Data(text.utf8)))
        }
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        for text in held { transport.sendInput(Data(text.utf8)) }
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        return (transport, events, second)
    }

    private func expectInput(_ texts: [String], _ id: UUID, on helper: TestFrameClient) async {
        for text in texts { #expect(await helper.next() == .input(sessionID: id, Data(text.utf8))) }
    }

    /// Nothing else went to the helper or to the Tab.
    private func expectNothingMore(_ rig: Rig, _ events: AsyncMailbox<TransportEvent>, on helper: TestFrameClient) async {
        rig.client.send(.listSessions)
        #expect(await helper.next() == .listSessions)
        await rig.settle()
        #expect(events.buffered.isEmpty)
    }

    @Test(arguments: [(0, ["rm -rf ", "./"]), (7, ["./"]), (9, [])] as [(UInt64, [String])])
    func onlyTheInputThatDidNotArriveIsSentAgain(received: UInt64, again: [String]) async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["rm -rf ", "./"], held: ["x"])
        await rig.settle()
        #expect(second.messages.buffered.isEmpty, "nothing goes out before the answer")
        second.send(.attached(Self.info(id, received: received)))
        #expect(await events.next() == .attached)
        await expectInput(again + ["x"], id, on: second)
        transport.sendInput(Data("\r".utf8))
        await expectInput(["\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test func aSecondLossBeforeTheAnswerKeepsEverything() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["a", "b"], held: ["c"])
        second.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        transport.sendInput(Data("d".utf8))
        await rig.settle()
        await rig.clock.advance(by: .seconds(1))
        let third = try await rig.connectedHelper()
        #expect(await third.next()?.withoutStream == .attach(sessionID: id))
        third.send(.attached(Self.info(id, received: 1)))
        #expect(await events.next() == .attached)
        await expectInput(["b", "c", "d"], id, on: third)
        await expectNothingMore(rig, events, on: third)
        third.close()
    }

    /// The rest was sent, and that connection is lost as well.
    @Test func aLossAfterTheRestWasSentCountsOn() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["a", "b"], held: ["c"])
        second.send(.attached(Self.info(id, received: 1)))
        #expect(await events.next() == .attached)
        await expectInput(["b", "c"], id, on: second)
        second.close()
        #expect(await events.next() == .reattaching)
        let third = try await rig.connectedHelper()
        #expect(await third.next()?.withoutStream == .attach(sessionID: id))
        third.send(.attached(Self.info(id, received: 2)))
        #expect(await events.next() == .attached)
        await expectInput(["c"], id, on: third)
        await expectNothingMore(rig, events, on: third)
        withExtendedLifetime(transport) {}
        third.close()
    }

    @Test func theSameStreamIsNamedOnEveryConnection() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let transport = HostSocketTransport(client: rig.client)
        transport.attach(sessionID: id) { _ in }
        let stream = try #require(await first.next()?.inputStream)
        #expect(stream.isNew)
        first.close()
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.inputStream == stream, "still new: nothing was typed")
        second.send(.attached(Self.info(id, received: 0)))
        transport.sendInput(Data("a".utf8))
        await expectInput(["a"], id, on: second)
        second.close()
        let third = try await rig.connectedHelper()
        #expect(await third.next()?.inputStream == HostInputStream(id: stream.id, isNew: false))
        third.close()
    }

    @Test(arguments: [true, false])
    func aReconnectWithNothingInDoubtIsSilent(olderHelper: Bool) async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["\u{1B}[I"], held: [])
        second.send(.attached(Self.info(id, received: olderHelper ? nil : 3)))
        #expect(await events.next() == .attached)
        for key in ["l", "s", "\r"] { transport.sendInput(Data(key.utf8)) }
        await expectInput(["l", "s", "\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test func anOlderHelperInDoubtIsReportedAndHoldsOneReturn() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["rm -rf "], held: ["./"])
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(await events.next() == .inputLost)
        for key in ["x", "\r"] { transport.sendInput(Data(key.utf8)) }
        #expect(await events.next() == .inputLost, "the Return is kept back")
        transport.sendInput(Data("\r".utf8))
        await expectInput(["x", "\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test func anOlderHelperGetsWhatNeverLeft() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: [], held: ["l", "s\r"])
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        await expectInput(["l", "s\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        withExtendedLifetime(transport) {}
        second.close()
    }

    @Test func aFullScreenProgramGetsKeysRightAfterALoss() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lost(rig, id, sent: ["j"], held: ["j"])
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(await events.next() == .inputLost)
        transport.sendInput(Data("q".utf8))
        await expectInput(["q"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    /// The older helper answers no count, so only a heartbeat tells what it read.
    @Test(arguments: [true, false])
    func aHeartbeatAnswerConfirmsOnlyWhatWasSentBeforeIt(typesAfterIt: Bool) async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        transport.sendInput(Data("a".utf8))
        await expectInput(["a"], id, on: first)
        #expect(await rig.clock.waitForSleepers(1))
        await rig.clock.advance(by: .seconds(5))
        #expect(await first.next() == .heartbeat)
        if typesAfterIt {
            transport.sendInput(Data("b".utf8))
            await expectInput(["b"], id, on: first)
        }
        first.send(.heartbeat)
        // One that nobody asked for confirms nothing.
        first.send(.heartbeat)
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        if typesAfterIt { #expect(await events.next() == .inputLost) }
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test func outputDoesNotConfirmInput() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        transport.sendInput(Data("a".utf8))
        await expectInput(["a"], id, on: first)
        first.send(.output(sessionID: id, Data("out".utf8)))
        #expect(await events.next() == .output(Data("out".utf8)))
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(await events.next() == .inputLost)
        second.close()
    }

    /// Types before the `create` is answered, loses the connection, and
    /// returns the second one, whose `create` isn't answered yet.
    private func lostCreate(_ rig: Rig, _ id: UUID, sent: [String], held: [String]) async throws -> (HostSocketTransport, AsyncMailbox<TransportEvent>, TestFrameClient) {
        let first = try await rig.connectedHelper()
        let transport = HostSocketTransport(client: rig.client)
        let events = AsyncMailbox<TransportEvent>()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        guard case .create? = await first.next() else { throw Missing(what: "create") }
        for text in sent { transport.sendInput(Data(text.utf8)) }
        await expectInput(sent, id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        for text in held { transport.sendInput(Data(text.utf8)) }
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        guard case .create? = await second.next() else { throw Missing(what: "second create") }
        return (transport, events, second)
    }

    /// #1123: the helper held `rm -rf ` for a shell that waits for an older
    /// one to close, and dropped it with the connection.
    @Test(arguments: [true, false])
    func aLineBegunBeforeAnUnansweredCreateWasLostDoesNotRun(olderHelper: Bool) async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lostCreate(rig, id, sent: ["rm -rf "], held: ["./"])
        second.send(.created(sessionID: id, pid: 9, inputReceived: olderHelper ? nil : 0))
        if olderHelper {
            #expect(await events.next() == .inputLost)
            for key in ["x", "\r"] { transport.sendInput(Data(key.utf8)) }
            #expect(await events.next() == .inputLost)
            await expectInput(["x"], id, on: second)
        } else {
            for key in ["x", "\r"] { transport.sendInput(Data(key.utf8)) }
            await expectInput(["rm -rf ", "./", "x", "\r"], id, on: second)
        }
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test(arguments: [true, false])
    func wholeLinesLostWithAnUnansweredCreateAreReportedAtOnce(olderHelper: Bool) async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lostCreate(rig, id, sent: ["make\r"], held: [])
        second.send(.created(sessionID: id, pid: 9, inputReceived: olderHelper ? nil : 0))
        if olderHelper { #expect(await events.next() == .inputLost) }
        transport.sendInput(Data("ls\r".utf8))
        await expectInput(olderHelper ? ["ls\r"] : ["make\r", "ls\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    @Test func controlCTypedBeforeALostCreateDoesNotReachTheNewShell() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let id = UUID()
        let (transport, events, second) = try await lostCreate(rig, id, sent: ["make\r", "\u{03}"], held: ["l", "s\r"])
        second.send(.created(sessionID: id, pid: 9, inputReceived: 0))
        await expectInput(["l", "s\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        withExtendedLifetime(transport) {}
        second.close()
    }

    /// The helper may still drop what it holds for a waiting `create`, though
    /// it has read it.
    @Test func aHeartbeatConfirmsNothingBeforeTheCreateIsAnswered() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let transport = HostSocketTransport(client: rig.client)
        let events = AsyncMailbox<TransportEvent>()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        guard case .create? = await first.next() else { throw Missing(what: "create") }
        transport.sendInput(Data("ls\r".utf8))
        await expectInput(["ls\r"], id, on: first)
        #expect(await rig.clock.waitForSleepers(1))
        await rig.clock.advance(by: .seconds(5))
        #expect(await first.next() == .heartbeat)
        first.send(.heartbeat)
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        guard case .create? = await second.next() else { throw Missing(what: "second create") }
        second.send(.created(sessionID: id, pid: 9, inputReceived: 0))
        await expectInput(["ls\r"], id, on: second)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    /// The first helper may have run the line, and ended with its shell.
    @Test func aNewHelperNeverRunsWhatTheLostOneMayHaveRun() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let transport = HostSocketTransport(client: rig.client)
        let events = AsyncMailbox<TransportEvent>()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        guard case .create? = await first.next() else { throw Missing(what: "create") }
        transport.sendInput(Data("make\r".utf8))
        await expectInput(["make\r"], id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.helper()
        second.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4343)))
        guard case .create? = await second.next() else { throw Missing(what: "second create") }
        second.send(.created(sessionID: id, pid: 9, inputReceived: 0))
        #expect(await events.next() == .inputLost)
        await expectNothingMore(rig, events, on: second)
        second.close()
    }

    /// The connection goes while the first frames of a new Tab are written:
    /// what waited behind its `create` stays before what is typed later.
    @Test func inputBehindACreateThatWasJustSentKeepsItsOrder() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let first = try await rig.connectedHelper()
        let (other, id) = (UUID(), UUID())
        let (otherTransport, events) = try await rig.attached(other, on: first)
        first.pauseReading()
        otherTransport.sendInput(Data(repeating: 0x61, count: 4 * 1024 * 1024))
        let transport = HostSocketTransport(client: rig.client)
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { _ in }
        for key in ["1", "2"] { transport.sendInput(Data(key.utf8)) }
        await rig.settle()
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        transport.sendInput(Data("3".utf8))
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: other))
        let create = await second.next()
        #expect(create?.inputStream?.isNew == true)
        // An older helper: none of it left, so all of it goes.
        second.send(.created(sessionID: id, pid: 9))
        await expectInput(["1", "2", "3"], id, on: second)
        second.close()
    }

    /// A real helper, and the connection lost after each frame of a line. The
    /// frames left in the old connection arrive after the new one attached.
    @Test(arguments: 0...5)
    func aLineSplitByALostConnectionArrivesOnce(arrived: Int) async throws {
        let harness = SupervisorHarness()
        let rig = rig()
        let id = UUID()
        let keys = ["r", "m", " x", "\r", "y"]
        let first = try await rig.connectedHelper()
        let transport = HostSocketTransport(client: rig.client)
        let events = AsyncMailbox<TransportEvent>()
        transport.start(sessionID: id, spec: SupervisorHarness.spec(), xpixel: 0, ypixel: 0) { events.put($0) }
        let old = try #require(await harness.connectedClient())
        old.send(try #require(await first.next()))
        first.send(try #require(await old.next()))
        for key in keys { transport.sendInput(Data(key.utf8)) }
        var frames: [HostMessage] = []
        for _ in keys { frames.append(try #require(await first.next())) }
        for frame in frames.prefix(arrived) { old.send(frame) }
        #expect(await old.settle().isEmpty)
        first.close()
        #expect(await events.next() == .reattaching)

        let second = try await rig.connectedHelper()
        let new = try #require(await harness.connectedClient())
        new.send(try #require(await second.next()))
        let attached = try #require(await new.next(where: { if case .attached = $0 { true } else { false } }))
        for frame in frames.dropFirst(arrived) { old.send(frame) }
        #expect(await old.settle().isEmpty)
        second.send(attached)
        transport.sendInput(Data("|".utf8))
        for _ in 0...(keys.count - arrived) { new.send(try #require(await second.next())) }
        let shell = try #require(harness.spawner.shell(0))
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "|") == "rm x\ry|")
        #expect(await events.next() == .attached)
        await rig.settle()
        #expect(events.buffered.isEmpty)
        for client in [first, second, old, new] { client.close() }
    }

    @Test func anUnansweredListIsAskedAgain() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        rig.client.listSessions { lists.put($0) }
        #expect(await first.next() == .listSessions)
        first.close()
        let second = try await rig.connectedHelper()
        #expect(await second.next() == .listSessions)
        let info = Self.info(UUID())
        second.send(.sessions([info]))
        #expect(await lists.next() == .some([info]))
        await rig.settle()
        #expect(lists.buffered.isEmpty)
        second.close()
    }

    /// Without a Terminal Session: each connection fails on the list.
    @Test func aConnectionLostOnEachListKeepsTheLimit() async throws {
        let rig = rig()
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        let first = try await rig.connectedHelper()
        rig.client.listSessions { lists.put($0) }
        #expect(await first.next() == .listSessions)
        first.close()
        for _ in 0..<10 {
            let helper = try await rig.connectedHelper()
            #expect(await helper.next() == .listSessions)
            helper.close()
            // Before this the heartbeat sleeps too.
            #expect(await rig.status.next { $0 == .connecting } != nil)
            // The limit and the delay.
            #expect(await rig.clock.waitForSleepers(2))
            await rig.clock.advance(by: .seconds(2))
        }
        #expect(await lists.next() == .some(nil))
        #expect(rig.isUnavailable)
    }

    @Test func theHelperStaysProtectedWhileItsConnectionIsMadeAgain() {
        let connected = HostClient.Status.connected(helperPID: 42, helperVersion: "test", protocolVersion: 1)
        #expect(HostClient.protectedHelperPID(connected, before: nil) == 42)
        #expect(HostClient.protectedHelperPID(.connecting, before: 42) == 42)
        #expect(HostClient.protectedHelperPID(.connecting, before: nil) == nil)
        #expect(HostClient.protectedHelperPID(.unavailable("gone"), before: 42) == nil)
    }

    @Test func aHelperStartedAnewEndsTheTabs() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let id = UUID()
        let (transport, events) = try await rig.attached(id, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        let unknown = HostMessage.error(HostErrorReply(code: .unknownSession, message: "No terminal \(id).", sessionID: id))
        second.send(unknown)
        // The answer to a size that was sent behind the attach.
        second.send(unknown)
        #expect(await events.next() == .failed("Lost the terminal helper."))
        // Answered after both errors.
        let lists = AsyncMailbox<[HostSessionInfo]?>()
        rig.client.listSessions { lists.put($0) }
        #expect(await second.next() == .listSessions)
        second.send(.sessions([]))
        #expect(await lists.next() == .some([]))
        #expect(events.buffered.isEmpty)
        withExtendedLifetime(transport) {}
        second.close()
    }

    /// A restored Tab attaches when it is first shown, which can be after the
    /// helper that had its program is gone.
    @Test func aTabFirstShownAfterThatSaysTheHelperWasLost() async throws {
        let rig = rig()
        let helper = try await rig.connectedHelper()
        let id = UUID()
        let transport = HostSocketTransport(client: rig.client, restoredSessionID: id)
        let events = AsyncMailbox<TransportEvent>()
        transport.attach(sessionID: id) { events.put($0) }
        #expect(await helper.next()?.withoutStream == .attach(sessionID: id))
        helper.send(.error(HostErrorReply(code: .unknownSession, message: "No terminal \(id).", sessionID: id)))
        #expect(await events.next() == .failed("Lost the terminal helper."))
        withExtendedLifetime(transport) {}
        helper.close()
    }

    @Test func theReconnectGivesUpAfterTheBound() async throws {
        let clock = TestClock()
        let opener = FirstConnectOpener()
        let client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: .standard)
        let events = AsyncMailbox<TransportEvent>()
        let transport = try await Self.attachedTransport(client, opener: opener, events: events)
        opener.helper.close()
        #expect(await events.next() == .reattaching)
        // This open is never answered, so only the limit sleeps.
        guard let late = await opener.held.next() else { throw Missing(what: "second open") }
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(19_999)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await events.next() == .failed("Lost the terminal helper."))
        #expect({ if case .unavailable = client.currentStatus { true } else { false } }())

        // An answer after that must not bring half a connection back.
        let (stray, fd) = TestFrameClient.pair()
        late(fd, nil)
        // The end of the stream, not the wait's own limit.
        #expect(await stray.messages.next() == .some(nil))
        #expect({ if case .unavailable = client.currentStatus { true } else { false } }())
        withExtendedLifetime(transport) {}
        stray.close()
    }

    @Test func sleepDoesNotUseUpTheBound() async throws {
        let clock = TestClock()
        let opener = FirstConnectOpener()
        let client = HostClient(opener: opener, clock: clock, helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current, retry: .standard)
        let events = AsyncMailbox<TransportEvent>()
        let transport = try await Self.attachedTransport(client, opener: opener, events: events)
        opener.helper.close()
        #expect(await events.next() == .reattaching)
        #expect(await opener.held.next() != nil)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(5)) == 0)
        #expect(await clock.sleepMac(for: .seconds(3600)) == 1)
        // It waits for the rest.
        #expect(await clock.waitForSleepers(1))
        #expect(client.currentStatus == .connecting)
        #expect(await clock.advance(by: .milliseconds(14_999)) == 0)
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        #expect(await events.next() == .failed("Lost the terminal helper."))
        withExtendedLifetime(transport) {}
    }

    private static func attachedTransport(_ client: HostClient, opener: FirstConnectOpener, events: AsyncMailbox<TransportEvent>) async throws -> HostSocketTransport {
        client.start()
        guard case .hello? = await opener.helper.next() else { throw Missing(what: "hello") }
        opener.helper.send(ack)
        let id = UUID()
        let transport = HostSocketTransport(client: client)
        transport.attach(sessionID: id) { events.put($0) }
        #expect(await opener.helper.next()?.withoutStream == .attach(sessionID: id))
        opener.helper.send(.attached(info(id)))
        #expect(await events.next() == .attached)
        return transport
    }

    /// Ending the helper would end every program in it.
    @Test func aReconnectNeverReplacesTheHelper() async throws {
        let recovery = FakeRecovery(atOnce: true)
        let rig = rig([.connect, .reject(peer: 82523)], recovery: recovery)
        let first = try await rig.connectedHelper()
        let (transport, events) = try await rig.attached(UUID(), on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        await runOutTheRetries(rig, sleepers: 2)
        #expect(await events.next() == .failed("Lost the terminal helper."))
        #expect(rig.isUnavailable)
        #expect(recovery.callCount == 0)
        withExtendedLifetime(transport) {}
    }

    @Test func afterALossTheNextCycleDoesNotReplaceTheHelper() async throws {
        let recovery = FakeRecovery(atOnce: true)
        let rig = rig([.connect, .reject(peer: 82523)], recovery: recovery)
        let first = try await rig.connectedHelper()
        let (transport, events) = try await rig.attached(UUID(), on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        await runOutTheRetries(rig, sleepers: 2)
        #expect(await events.next() == .failed("Lost the terminal helper."))
        _ = await rig.status.next { if case .unavailable = $0 { true } else { false } }
        rig.client.start()
        await runOutTheRetries(rig, sleepers: 1)
        #expect(await rig.status.next { if case .unavailable = $0 { true } else { false } } != nil)
        #expect(recovery.callCount == 0)
        withExtendedLifetime(transport) {}
    }

    /// The ten retry sleeps of one 20 s limit.
    private func runOutTheRetries(_ rig: Rig, sleepers: Int) async {
        for _ in 0..<10 {
            #expect(await rig.clock.waitForSleepers(sleepers))
            await rig.clock.advance(by: .seconds(2))
        }
    }

    // MARK: A helper that takes the connection and never answers (#1110)

    private struct SilentRig {
        let clock = TestClock()
        let attemptClock = TestClock()
        let opener = SilentOpener()
        let client: HostClient

        init(recovery: FakeRecovery) {
            client = HostClient(opener: opener, clock: clock, attemptClock: attemptClock, helloTimeout: 5, protocolVersion: HostProtocolVersion.current, retry: .standard, recovery: recovery)
        }

        func connect() async throws -> TestFrameClient {
            guard let helper = await opener.opens.next()?.connect(), case .hello? = await helper.next() else { throw Missing(what: "open") }
            helper.send(HostClientReconnectTests.ack)
            return helper
        }

        /// Connected, with one attached Terminal Session, then lost.
        func lose(_ id: UUID, _ events: AsyncMailbox<TransportEvent>) async throws -> HostSocketTransport {
            client.start()
            let helper = try await connect()
            let transport = HostSocketTransport(client: client)
            transport.attach(sessionID: id) { events.put($0) }
            #expect(await helper.next()?.withoutStream == .attach(sessionID: id))
            helper.send(.attached(HostClientReconnectTests.info(id)))
            #expect(await events.next() == .attached)
            helper.close()
            #expect(await events.next() == .reattaching)
            return transport
        }

        /// The open attempt gets no answer. Leaves the retry delay and the
        /// limit asleep.
        func timeOut() async {
            #expect(await opener.opens.next() != nil)
            #expect(await attemptClock.waitForSleepers(1))
            #expect(await clock.waitForSleepers(1))
            await clock.advance(by: .seconds(5))
            #expect(await attemptClock.advance(by: .seconds(5)) == 1)
            #expect(await clock.waitForSleepers(2))
        }

        var lastKind: HostConnectFailure.Kind? { client.queue.sync { client.lastCycleFailure?.kind } }
    }

    @Test func aSilentOpenInAReconnectIsTriedAgainWithinTheCycle() async throws {
        let rig = SilentRig(recovery: FakeRecovery())
        let id = UUID()
        let events = AsyncMailbox<TransportEvent>()
        let transport = try await rig.lose(id, events)
        await rig.timeOut()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connect()
        #expect(await second.next()?.withoutStream == .attach(sessionID: id))
        second.send(.attached(Self.info(id)))
        #expect(await events.next() == .attached)
        #expect(rig.opener.openCount == 3)
        withExtendedLifetime(transport) {}
        second.close()
    }

    /// Whatever the last error was: that helper had the programs in use.
    @Test(arguments: [true, false])
    func aSilentReconnectIsReportedAsUnresponsive(refusedAtTheEnd: Bool) async throws {
        let recovery = FakeRecovery(atOnce: true)
        let rig = SilentRig(recovery: recovery)
        let events = AsyncMailbox<TransportEvent>()
        let transport = try await rig.lose(UUID(), events)
        for delay in [Duration.milliseconds(250), .milliseconds(500), .seconds(1)] {
            await rig.timeOut()
            await rig.clock.advance(by: delay)
        }
        // 16.75 s are gone; the fourth attempt can't be followed by another.
        guard let last = await rig.opener.opens.next() else { throw Missing(what: "fourth open") }
        if refusedAtTheEnd {
            last.reject(peer: 82523)
            #expect(await rig.clock.waitForSleepers(2))
        }
        await rig.clock.advance(by: .milliseconds(3250))
        #expect(await events.next() == .failed("Lost the terminal helper."))
        #expect(rig.lastKind == .unresponsive)
        #expect(recovery.callCount == 0)
        withExtendedLifetime(transport) {}
    }

    /// They have a screen; a Tab opened meanwhile has none.
    @Test func attachedTabsShowNoWaitingLineAndANewTabDoes() async throws {
        let rig = SilentRig(recovery: FakeRecovery())
        func bridge(_ sink: FakeSurfaceSink, _ told: AsyncMailbox<Bool>) -> HostTerminalBridge {
            let id = UUID()
            let bridge = HostTerminalBridge(tabID: id, inputs: HostClientTests.inputs, transport: HostSocketTransport(client: rig.client), fallback: { FakeTransport() })
            bridge.setSink(sink)
            rig.client.whenDelayed(id) { [weak bridge] in
                bridge?.showWaiting()
                told.put(true)
            }
            bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            return bridge
        }
        let (attachedSink, newSink) = (FakeSurfaceSink(), FakeSurfaceSink())
        let (attachedTold, newTold) = (AsyncMailbox<Bool>(), AsyncMailbox<Bool>())
        rig.client.start()
        let attached = bridge(attachedSink, attachedTold)
        let first = try await rig.connect()
        guard case .create? = await first.next() else { throw Missing(what: "create") }
        first.send(.created(sessionID: attached.tabID, pid: 9))
        first.send(.output(sessionID: attached.tabID, Data("$ ".utf8)))
        // Answered after the output was handled.
        let lists = AsyncMailbox<Bool>()
        rig.client.listSessions { _ in lists.put(true) }
        guard case .listSessions? = await first.next(where: { $0 == .listSessions }) else { throw Missing(what: "list") }
        first.send(.sessions([]))
        #expect(await lists.next() == true)
        first.close()

        // The open of the reconnect: from now on the client is connecting.
        guard await rig.opener.opens.next() != nil else { throw Missing(what: "second open") }
        let new = bridge(newSink, newTold)
        rig.client.queue.sync {}
        #expect(await rig.attemptClock.waitForSleepers(1))
        #expect(await rig.attemptClock.advance(by: .seconds(5)) == 1)
        #expect(await newTold.next() == true)
        #expect(newSink.calls == [.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.waitingMessage))])
        #expect(attachedSink.calls == [.receive(Data("$ ".utf8))])
        #expect(attachedTold.buffered.isEmpty)
        withExtendedLifetime((attached, new)) {}
    }

    @Test func aTabClosedMeanwhileIsClosedInTheHelper() async throws {
        let rig = rig([.connect, .unreachable, .connect])
        let first = try await rig.connectedHelper()
        let (id, other) = (UUID(), UUID())
        let (transport, events) = try await rig.attached(id, on: first)
        let (otherTransport, _) = try await rig.attached(other, on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        #expect(await rig.clock.waitForSleepers(2))
        transport.close()
        await rig.settle()
        await rig.clock.advance(by: .milliseconds(250))
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: other))
        #expect(await second.next() == .close(sessionID: id))
        withExtendedLifetime(otherTransport) {}
        second.close()
    }

    /// A close the socket didn't take isn't lost with it: the program would
    /// run on without a Tab.
    @Test func anUnsentCloseIsSentAfterTheReconnect() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let (id, other) = (UUID(), UUID())
        let (transport, _) = try await rig.attached(id, on: first)
        let (otherTransport, otherEvents) = try await rig.attached(other, on: first)
        first.pauseReading()
        otherTransport.sendInput(Data(repeating: 0x61, count: 4 * 1024 * 1024))
        transport.close()
        await rig.settle()
        first.close()
        #expect(await otherEvents.next() == .reattaching)
        let second = try await rig.connectedHelper()
        #expect(await second.next() == .close(sessionID: id))
        #expect(await second.next()?.withoutStream == .attach(sessionID: other))
        second.close()
    }

    @Test func anExitedTerminalIsNotAttachedAgain() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let (id, other) = (UUID(), UUID())
        let (transport, events) = try await rig.attached(id, on: first)
        let (otherTransport, _) = try await rig.attached(other, on: first)
        first.send(.exited(HostExited(sessionID: id, status: 0, runtimeMilliseconds: 5)))
        #expect(await events.next() == .exited(status: 0, runtimeMilliseconds: 5))
        first.close()
        let second = try await rig.connectedHelper()
        #expect(await second.next()?.withoutStream == .attach(sessionID: other))
        rig.client.send(.heartbeat)
        #expect(await second.next() == .heartbeat)
        #expect(events.buffered.isEmpty)
        withExtendedLifetime((transport, otherTransport)) {}
        second.close()
    }

    @Test func noReconnectAfterKillHelper() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let (transport, events) = try await rig.attached(UUID(), on: first)
        rig.client.shutdownHelper()
        #expect(await first.next() == .shutdown)
        first.close()
        #expect(await events.next() == .failed("Lost the terminal helper."))
        #expect(rig.isUnavailable)
        #expect(rig.opener.openCount == 1)
        withExtendedLifetime(transport) {}
    }

    /// Lost again before everything is back: a delay between the attempts
    /// and the first loss's limit, so a helper that fails on every attach
    /// can't keep Batty connecting for good.
    @Test func aConnectionLostWhileAttachingKeepsTheLimit() async throws {
        let rig = rig()
        let first = try await rig.connectedHelper()
        let (transport, events) = try await rig.attached(UUID(), on: first)
        first.close()
        #expect(await events.next() == .reattaching)
        for _ in 0..<10 {
            let helper = try await rig.connectedHelper()
            guard case .attach? = await helper.next() else { throw Missing(what: "attach") }
            helper.close()
            #expect(await events.next() == .reattaching)
            // The limit and the delay.
            #expect(await rig.clock.waitForSleepers(2))
            await rig.clock.advance(by: .seconds(2))
        }
        #expect(await events.next() == .failed("Lost the terminal helper."))
        withExtendedLifetime(transport) {}
    }
}

/// Connects the first time; every later open waits for the test.
nonisolated final class FirstConnectOpener: HostChannelOpening, @unchecked Sendable {
    let helper: TestFrameClient
    let held = AsyncMailbox<@Sendable (Int32?, String?) -> Void>()
    private let clientFD: Int32
    private let once = HostOnce()

    init() {
        (helper, clientFD) = TestFrameClient.pair()
    }

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        if once.claim() { completion(clientFD, nil) } else { held.put(completion) }
    }
}
