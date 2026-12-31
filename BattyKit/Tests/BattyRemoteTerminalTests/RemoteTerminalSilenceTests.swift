// RemoteTerminalSilenceTests.swift

@testable import BattyHostTestSupport
import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A live Tab whose server stops answering (#0921): it says so and stays as it is.
nonisolated struct RemoteTerminalSilenceTests {
    typealias Base = RemoteTerminalBridgeTests
    static let dead = GatewayStreamEnded.Reason.failed(GatewayCallError(URLError(.timedOut)))

    private func typed(on open: FakeRemoteChannel.Open) -> [String] {
        open.handle.sent.buffered.compactMap { if case .sequencedInput(_, let data) = $0 { String(decoding: data, as: UTF8.self) } else { nil } }
    }

    /// The helper gave the silent stream up; returns the next one, a second later.
    private func reopened(_ harness: RemoteTerminalBridgeFixtures.Harness, _ open: FakeRemoteChannel.Open) async throws -> FakeRemoteChannel.Open {
        open.events(.ended(Self.dead, terminal: nil))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        return try await harness.nextOpen()
    }

    // MARK: - The connection

    @Test func aSilentTabStaysLiveAndSaysSo() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.silence(true))
        #expect(harness.bridge.snapshot.isSilent)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(await harness.states.next { $0.isSilent } != nil)
        open.events(.silence(false))
        #expect(!harness.bridge.snapshot.isSilent)
        #expect(await harness.states.next { !$0.isSilent } != nil)
        #expect(open.handle.closed.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func typingIntoASilentTabIsSentOnce() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.silence(true))
        for key in ["l", "s", "\r"] { harness.bridge.handleWrite(Data(key.utf8)) }
        open.events(.silence(false))
        for seq in 1...3 { open.events(.frame(.inputAck(seq: UInt64(seq)))) }
        #expect(typed(on: open) == ["l", "s", "\r"])
        #expect(harness.bridge.snapshot.lostInput == nil)
    }

    @Test func aSilentTabThatDropsReportsUnconfirmedTyping() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.silence(true))
        harness.bridge.handleWrite(Data("ls\r".utf8))
        let second = try await reopened(harness, open)
        #expect(!harness.bridge.snapshot.isSilent)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.lostInput == RemoteLostInput(sequence: 1))
        #expect(typed(on: second).isEmpty)
    }

    @Test func aReturnAfterAnUnconfirmedLineIsKeptBack() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.silence(true))
        harness.bridge.handleWrite(Data("rm -rf ".utf8))
        let second = try await reopened(harness, open)
        second.events(.frame(.replayEnd))
        for key in ["./x", "\r"] { harness.bridge.handleWrite(Data(key.utf8)) }
        #expect(typed(on: second) == ["./x"])
        #expect(harness.bridge.snapshot.lostInput?.keptReturn == true)
    }

    @Test func anObserverStaysAnObserver() async throws {
        let harness = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(RemoteTerminalBridgeFixtures.serving([RemoteTerminalBridgeFixtures.info(controller: "MacBook Pro")], capabilities: nil))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.silence(true))
        #expect(harness.bridge.snapshot.isSilent)
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        let second = try await reopened(harness, open)
        #expect(second.role == .observer)
    }

    @Test func anOldStreamsSilenceIsIgnored() async throws {
        let (harness, first) = try await Base.liveController()
        first.events(.silence(true))
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        #expect(!harness.bridge.snapshot.isSilent)
        second.events(.frame(.replayEnd))
        first.events(.silence(true))
        #expect(!harness.bridge.snapshot.isSilent)
        second.events(.silence(true))
        first.events(.silence(false))
        #expect(harness.bridge.snapshot.isSilent)
    }

    @Test func aProgramsQuestionOutlivesASilence() async throws {
        let channel = FakeRemoteChannel()
        let events = AsyncMailbox<RemoteProgramRequestEvent>()
        let bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: .controller), channel: channel, clock: TestClock(),
                                          onProgramRequest: { events.put($0) })
        bridge.setSink(RecordingRemoteSink())
        bridge.start()
        bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
        let open = try #require(await channel.opens.next())
        await bridge.pendingAttach?.value
        open.events(.frame(.replayEnd))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.request("r1")))
        open.events(.frame(RemoteTerminalBridgeProgramRequestFixtures.Frames.proceed("r1")))
        guard case .ready(let request)? = await events.next() else {
            Issue.record("expected the request")
            return
        }
        open.events(.silence(true))
        #expect(bridge.claimProgramRequest(request.key))
        open.events(.silence(false))
        #expect(events.buffered.isEmpty)
        bridge.answerProgramRequest(request.key, Data("{}".utf8))
        #expect(open.handle.sent.buffered.contains(.clientReply(ClientRequestReply(id: "r1", answer: .done, body: "{}"))))
    }

    @Test func aListeningTabShowsNothingAndReconnects() async throws {
        let harness = RemoteTerminalBridgeListenTests.Harness()
        let open = try await harness.listening("$ ")
        open.events(.silence(true))
        #expect(!harness.bridge.snapshot.isSilent)
        #expect(harness.connection == .live(.controller))
        open.events(.ended(Self.dead, terminal: nil))
        try #require(await harness.clock.waitForSleepers(1))
        await harness.clock.advance(by: .seconds(1))
        _ = try await harness.nextOpen()
        #expect(harness.sink.calls.isEmpty)
    }

    /// The network's own signal does nothing to it: the helper asks.
    @Test func aNetworkChangeLeavesASilentTabAlone() async throws {
        let (harness, open) = try await Base.liveController()
        open.events(.silence(true))
        harness.bridge.networkUnavailable()
        harness.bridge.networkAvailable(trigger: .wake)
        #expect(harness.bridge.snapshot.isSilent)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(!harness.bridge.waitsForServer)
        #expect(harness.channel.opens.buffered.isEmpty)
    }
}

/// What the Tab shows meanwhile.
@MainActor
struct RemoteTabSilenceTests {
    static let text = "gordon isn't answering. Batty keeps trying."
    private let clock = TestClock()
    private let model: RemoteTabModel

    init() {
        model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock)
    }

    private func snapshot(_ connection: RemoteConnectionState = .live(.controller), silent: Bool = false, lostInput: RemoteLostInput? = nil) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: connection, isSilent: silent, lostInput: lostInput)
    }

    /// Not in the strip, which would resize a terminal this Tab controls.
    @Test func aNoticeSaysSoAtOnceAndTheScreenDims() {
        model.apply(snapshot())
        #expect(model.visibleNotice == nil)
        model.apply(snapshot(silent: true))
        #expect(model.visibleNotice?.text == Self.text)
        #expect(model.stripText == nil)
        #expect(model.statusLine == Self.text)
        #expect(model.dimsScreen)
        #expect(model.connection == .live(.controller))
    }

    @Test func anAnswerTakesTheNoticeAway() async {
        model.apply(snapshot(silent: true))
        await clock.advance(by: .seconds(2))
        model.apply(snapshot())
        #expect(model.visibleNotice == nil)
        #expect(!model.dimsScreen)
        #expect(model.statusLine == "On gordon · you control")
    }

    @Test func aQuickAnswerDoesNotMakeTheNoticeFlash() async throws {
        model.apply(snapshot(silent: true))
        await clock.advance(by: .milliseconds(200))
        model.apply(snapshot())
        #expect(model.visibleNotice?.text == Self.text)
        #expect(model.dimsScreen)
        try #require(await clock.waitForSleepers(1))
        // Silent again before it went: it just stays.
        model.apply(snapshot(silent: true))
        #expect(clock.pendingCount == 0)
        await clock.advance(by: .milliseconds(300))
        model.apply(snapshot())
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .milliseconds(1499)) == 0)
        let task = model.silenceTask
        #expect(await clock.advance(by: .milliseconds(1)) == 1)
        await task?.value
        #expect(model.visibleNotice == nil)
        #expect(!model.dimsScreen)
    }

    /// A dead connection that is replaced at once never brings up the strip, so nothing is resized.
    @Test func aQuickReconnectKeepsTheNoticeUntilItIsLive() async throws {
        var dims: [Bool] = []
        model.onDimsScreenChange = { dims.append($0) }
        model.apply(snapshot(silent: true))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        #expect(model.visibleNotice?.text == Self.text)
        #expect(model.stripText == nil)
        try #require(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(1))
        model.apply(snapshot())
        #expect(model.visibleNotice == nil)
        #expect(model.stripText == nil)
        #expect(dims == [true, false])
    }

    @Test func aSlowReconnectGoesFromTheNoticeToTheStrip() async throws {
        var dims: [Bool] = []
        model.onDimsScreenChange = { dims.append($0) }
        model.apply(snapshot(silent: true))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(2)) == 1)
        await model.stripTask?.value
        #expect(model.stripText == "Reconnecting to gordon…")
        #expect(model.visibleNotice == nil)
        #expect(dims == [true])
    }

    @Test func typingWhileItReconnectsBringsTheStrip() {
        model.apply(snapshot(silent: true))
        model.apply(snapshot(.reconnecting(attempt: 1)))
        model.noteUserInput(showHint: { false })
        #expect(model.stripText == "Reconnecting to gordon…")
        #expect(model.visibleNotice == nil)
        #expect(model.dimsScreen)
    }

    @Test func aServerThatIsGoneTakesTheNoticeAway() {
        model.apply(snapshot(silent: true))
        model.apply(snapshot(.unreachable))
        #expect(model.visibleNotice == nil)
        #expect(model.stripText != nil)
        #expect(model.dimsScreen)
    }

    /// Both can show at once, each for its own time.
    @Test func theSentenceAboutLostTypingStaysInTheStrip() async throws {
        let lost = RemoteLostInput(sequence: 1)
        model.apply(snapshot(lostInput: lost))
        model.apply(snapshot(silent: true, lostInput: lost))
        #expect(model.stripText == "Some of what you typed may not have reached gordon.")
        #expect(model.visibleNotice?.text == Self.text)
        try #require(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(10)) == 1)
        await model.stripTask?.value
        #expect(model.stripText == nil)
        #expect(model.visibleNotice?.text == Self.text)
        #expect(model.dimsScreen)
    }

    @Test func aNewServerNameAndANewRoleKeepTheNotice() {
        model.apply(snapshot(silent: true))
        model.updateServerName("yoyo")
        #expect(model.visibleNotice?.text == "yoyo isn't answering. Batty keeps trying.")
        model.apply(snapshot(.live(.observer), silent: true))
        #expect(model.visibleNotice?.text == "yoyo isn't answering. Batty keeps trying.")
        #expect(model.dimsScreen)
    }
}
