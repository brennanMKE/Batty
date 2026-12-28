// RemoteTerminalBridgeTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

nonisolated final class FakeRemoteHandle: RemoteStreamHandle, @unchecked Sendable {
    let sent = AsyncMailbox<StreamFrame>()
    let closed = AsyncMailbox<Bool>()

    /// Whether each frame was sent on the main thread.
    let sentOnMain = AsyncMailbox<Bool>()

    func send(_ frame: StreamFrame) {
        sentOnMain.put(Thread.isMainThread)
        sent.put(frame)
    }
    func close() { closed.put(true) }
    /// Gives what a test puts in `flushes`.
    let flushes = AsyncMailbox<Bool>()
    func flushed() async -> Bool { await flushes.next() ?? false }
}

/// Plays the gateway channel: records each open and call; the test drives
/// the stream events itself.
nonisolated final class FakeRemoteChannel: RemoteGatewayChannel, @unchecked Sendable {
    struct Open: Sendable {
        var terminalID: String
        var role: TerminalRole
        var ifUncontrolled: Bool
        var since: UInt64? = nil
        var advertisement: ClientAdvertisement? = nil
        var events: @Sendable (GatewayStreamEvent) -> Void
        var handle: FakeRemoteHandle
    }

    private let lock = NSLock()
    private var currentStatus: GatewayClient.Status = .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey, readsRawOutput: true, takesRunCalls: true))
    private var replies: (GatewayCall) -> Result<GatewayReply, GatewayCallError> = { _ in .success(.done) }
    let opens = AsyncMailbox<Open>()
    let calls = AsyncMailbox<GatewayCall>()

    func setStatus(_ status: GatewayClient.Status) { lock.withLock { currentStatus = status } }
    /// What the server's details list, for `offers`.
    /// `handedOver`: the server has the terminals from an older one, and names no program.
    func offer(_ capabilities: Set<String>, handedOver: Bool = false) { lock.withLock { (offered, namesPrograms) = (capabilities, !handedOver) } }
    private var offered: Set<String> = []
    func offers(_ capability: String, pin: String) -> Bool { lock.withLock { offered.contains(capability) } }
    private var namesPrograms = false
    func namesProgram(terminalID: String, pin: String) -> Bool { lock.withLock { namesPrograms } }
    func reply(_ replies: @escaping (GatewayCall) -> Result<GatewayReply, GatewayCallError>) { lock.withLock { self.replies = replies } }

    /// Runs once, in the `count`th wait for the helper from now, before it is answered.
    func duringWait(_ count: Int, _ body: @escaping @Sendable () -> Void) { lock.withLock { waitHook = (count, body) } }
    private var waitHook: (left: Int, body: @Sendable () -> Void)?

    func awaitConnected() async -> GatewayClient.Status {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            waitHook?.left -= 1
            guard waitHook?.left == 0 else { return nil }
            defer { waitHook = nil }
            return waitHook?.body
        }
        hook?()
        return lock.withLock { currentStatus }
    }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        let handle = FakeRemoteHandle()
        opens.put(Open(terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events, handle: handle))
        return handle
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        calls.put(call)
        switch lock.withLock({ replies })(call) {
        case .success(let reply): return reply
        case .failure(let error): throw error
        }
    }
}

nonisolated final class RecordingRemoteSink: RemoteSurfaceSink, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case receive(Data)
        case replay(Data)
        case unseenReplay(Data, from: Int)
        case discard
        case finish(UInt32)
        case wait
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    func reset() { lock.withLock { recorded.removeAll() } }
    /// Called outside the lock before live output is recorded, so a test can
    /// act while the bridge hands it over.
    var onReceive: (@Sendable (Data) -> Void)? {
        get { lock.withLock { receiveHook } }
        set { lock.withLock { receiveHook = newValue } }
    }
    private var receiveHook: (@Sendable (Data) -> Void)?

    func receive(_ data: Data) {
        onReceive?(data)
        lock.withLock { recorded.append(.receive(data)) }
    }
    /// Called outside the lock after a replay is recorded, so a test can act
    /// while the bridge is feeding it.
    var onReplay: (@Sendable (Data) -> Void)? {
        get { lock.withLock { replayHook } }
        set { lock.withLock { replayHook = newValue } }
    }
    private var replayHook: (@Sendable (Data) -> Void)?

    func receiveReplay(_ data: Data) {
        let hook = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            recorded.append(.replay(data))
            return replayHook
        }
        hook?(data)
    }
    func receiveReplay(_ data: Data, unseenFrom offset: Int) {
        let hook = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            recorded.append(.unseenReplay(data, from: offset))
            return replayHook
        }
        hook?(data)
    }
    func finish(exitCode: UInt32, runtimeMilliseconds: UInt64) { lock.withLock { recorded.append(.finish(exitCode)) } }
    /// Called outside the lock after a wait is recorded, so a test can act
    /// while the bridge waits for the parser.
    var onWait: (@Sendable () -> Void)? {
        get { lock.withLock { waitHook } }
        set { lock.withLock { waitHook = newValue } }
    }
    private var waitHook: (@Sendable () -> Void)?

    func waitForPendingOutput() -> Bool {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            recorded.append(.wait)
            return waitHook
        }
        hook?()
        return true
    }
    func discardPendingOutput() -> Int { lock.withLock { recorded.append(.discard) }; return 0 }
}

nonisolated extension RecordingRemoteSink {
    /// From now on every wait for the parser lasts until the main thread has
    /// laid the Tab out, as the real wait can. A queue stands in for the main
    /// thread. Says for each wait whether the layout came through; the limit
    /// only ends a hang.
    func layOutDuringWaits(_ bridge: RemoteTerminalBridge) -> AsyncMailbox<Bool> {
        let main = DispatchQueue(label: "stand-in for the main thread")
        let layouts = AsyncMailbox<Bool>()
        onWait = { [weak bridge] in
            guard let bridge else { return }
            let isLaidOut = DispatchSemaphore(value: 0)
            main.async {
                bridge.handleResize(RemoteTerminalBridgeTests.grid)
                bridge.observerLayoutSettled()
                isLaidOut.signal()
            }
            layouts.put(isLaidOut.wait(timeout: .now() + TestBounds.hangGuard) == .success)
        }
        return layouts
    }
}

nonisolated struct RemoteTerminalBridgeTests {
    static let server = RemoteServerRef(pin: "aa11bb22cc33", name: "gordon")
    static let grid = TerminalGrid(columns: 100, rows: 30, pixelWidth: 800, pixelHeight: 600)

    final class Harness: @unchecked Sendable {
        let channel: FakeRemoteChannel
        let sink = RecordingRemoteSink()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge: RemoteTerminalBridge

        init(request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel = FakeRemoteChannel(), savedModes: SavedTerminalModes? = nil, controls: RemoteControlRegistry? = nil, network: RemoteNetworkCoordinator? = nil, clientName: String = BelfryTerminalTags.clientName(for: .prod), isAgreed: Bool = false, isAgreedToControl: Bool = false) {
            self.channel = channel
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeTests.server, request: request, channel: channel, clock: clock, controls: controls, network: network, clientName: clientName, savedModes: savedModes, isAgreed: isAgreed, isAgreedToControl: isAgreedToControl) { states.put($0) }
            bridge.setSink(sink)
        }

        /// Starts and returns the first open.
        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeTests.grid)
            return try await nextOpen()
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func state(where predicate: @escaping @Sendable (RemoteConnectionState) -> Bool) async -> RemoteConnectionState? {
            await states.next { predicate($0.connection) }?.connection
        }
    }

    @Test func replayChunksAreFedOnceAtReplayEnd() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replay(Data("cd".utf8))))
        #expect(harness.sink.calls.isEmpty)
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("abcd".utf8))])
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func firstAttachReplayHasNoResetPrefix() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replay(Data("x".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls.last == .replay(Data("x".utf8)))
    }

    /// Belfry 0192 and 0194: a server's saved modes, how far typing got and who controls the terminal.
    @Test func newerServersFramesChangeNothing() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 5, end: 6, truncated: false, droppedBytes: 0, restore: "\u{1B}[?2004h"))))
        open.events(.frame(.replay(Data("x".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("x".utf8))])
        // Each reading of the snapshot has its own `sequence`.
        func now() -> RemoteTerminalSnapshot {
            var snapshot = harness.bridge.snapshot
            snapshot.sequence = 0
            return snapshot
        }
        let before = now()
        open.events(.frame(.inputProgress(InputProgress(written: 7, accepted: 9))))
        open.events(.frame(.control(TerminalControl(controller: "MacBook", controlledBy: .device(name: "MacBook", keyHash: "ffee")))))
        open.events(.frame(.control(.uncontrolled)))
        #expect(now() == before)
        #expect(before.connection == .live(.controller))
        #expect(harness.sink.calls.count == 2)
    }

    @Test func reattachReplayStartsWithReset() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        #expect(await first.handle.closed.next() == true)
        harness.sink.reset()
        second.events(.frame(.replay(Data("y".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("y".utf8))])
    }

    @Test func writesBeforeReplayEndAreDropped() async throws {
        let harness = Harness()
        let open = try await harness.start()
        harness.bridge.handleWrite(Data("\u{1B}[?1;2c".utf8))
        open.events(.frame(.replayEnd))
        harness.bridge.handleWrite(Data("ls".utf8))
        // The resize sent at replayEnd, then only the later write.
        #expect(await open.handle.sent.next() == .resize(Self.grid))
        #expect(await open.handle.sent.next() == .sequencedInput(seq: 1, Data("ls".utf8)))
    }

    @Test func liveOutputGoesThroughReceive() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data("hi".utf8))))
        #expect(harness.sink.calls.last == .receive(Data("hi".utf8)))
    }

    @Test func outputPastTheChunkWaitsForTheParser() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data(count: RemoteTerminalBridge.backpressureChunk))))
        #expect(harness.sink.calls.last == .wait)
    }

    @Test func controllerResizeBecomesResizeFrame() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        #expect(await open.handle.sent.next() == .resize(Self.grid))
        let smaller = TerminalGrid(columns: 40, rows: 10)
        harness.bridge.handleResize(smaller)
        #expect(await open.handle.sent.next() == .resize(smaller))
    }

    @Test func aLargeWriteIsSplitInOrder() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        #expect(await open.handle.sent.next() == .resize(Self.grid))
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 700 * 1024))
        harness.bridge.handleWrite(paste)
        let sent = open.handle.sent.buffered.compactMap { if case .sequencedInput(_, let data) = $0 { data } else { nil } }
        #expect(sent.count == 3)
        #expect(sent.allSatisfy { $0.count <= RemoteTerminalBridge.inputChunk })
        #expect(sent.reduce(Data(), +) == paste)
    }

    @Test func observerSendsNothing() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        harness.bridge.handleWrite(Data("x".utf8))
        harness.bridge.handleResize(TerminalGrid(columns: 10, rows: 5))
        #expect(open.handle.sent.buffered.isEmpty)
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    @Test func roleObserverFrameDemotesTheTab() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        #expect(await open.handle.sent.next() == .resize(Self.grid))
        open.events(.frame(.role(.observer)))
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(open.handle.sent.buffered.isEmpty)
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    @Test func geometryMetadataAndStatusAreStored() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.grid)))
        open.events(.frame(.metadata(TerminalMetadata(title: "vim"))))
        open.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/srv"))))
        let snapshot = harness.bridge.snapshot
        #expect(snapshot.grid == Self.grid)
        #expect(snapshot.metadata == TerminalMetadata(title: "vim", workingDirectory: "/srv"))
    }

    @Test func controllerExitFinishesTheSurface() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
        #expect(harness.sink.calls.last == .finish(1))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 1))
    }

    @Test func observerExitKeepsTheTabOpen() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        // The Pane's own grid, so the replay isn't held and no timer starts.
        open.events(.frame(.geometry(Self.grid)))
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.pendingHeldRelease == nil)
        open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
        #expect(!harness.sink.calls.contains(.finish(1)))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 1))
        // The stream's end after an exit schedules nothing: a retry would
        // set `.reconnecting` at once, before its task runs.
        open.events(.ended(.finished, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 1))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func closeAfterControllerExitForgets() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        harness.bridge.close()
        #expect(await open.handle.closed.next() == true)
        let forget = try #require(harness.bridge.closeForget)
        await forget.value
        #expect(harness.channel.calls.buffered == [.forget(Self.server.target, id: "t1")])
    }

    @Test func closeWithoutExitNeverTerminatesOrForgets() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.bridge.close()
        harness.bridge.close()
        #expect(await open.handle.closed.next() == true)
        #expect(harness.bridge.closeForget == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
        // Nothing reaches the surface after the close.
        harness.sink.reset()
        open.events(.frame(.output(Data("late".utf8))))
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func endOnServerSendsTerminate() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        guard case .success = await harness.bridge.endOnServer().value else {
            Issue.record("expected success")
            return
        }
        #expect(await harness.channel.calls.next() == .terminate(Self.server.target, id: "t1"))
        #expect(open.handle.closed.buffered.isEmpty)
    }

    @Test func forgetOnServerSendsForgetForAnEndedTerminal() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        guard case .success = await harness.bridge.forgetOnServer() else {
            Issue.record("expected success")
            return
        }
        let forget = await harness.channel.calls.next { if case .forget = $0 { true } else { false } }
        #expect(forget == .forget(Self.server.target, id: "t1"))
    }

    @Test func forgetOnServerRefusesWhileLive() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        guard case .failure = await harness.bridge.forgetOnServer() else {
            Issue.record("expected failure")
            return
        }
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func forgetOnServerReportsARefusalInTheSnapshot() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        let refusal = GatewayCallError.belfry(.http(status: 403, message: "not yours"))
        harness.channel.reply { _ in .failure(refusal) }
        guard case .failure(let error) = await harness.bridge.forgetOnServer() else {
            Issue.record("expected failure")
            return
        }
        #expect(error == refusal)
        #expect(harness.bridge.snapshot.forgetError == refusal)
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 0))
        // The next Forget clears it first.
        harness.channel.reply { _ in .success(.done) }
        guard case .success = await harness.bridge.forgetOnServer() else {
            Issue.record("expected success")
            return
        }
        #expect(harness.bridge.snapshot.forgetError == nil)
    }

    @Test func closeAfterForgetDoesNotForgetAgain() async throws {
        let harness = await restoreExited(savedRole: .controller)
        guard case .success = await harness.bridge.forgetOnServer() else {
            Issue.record("expected success")
            return
        }
        #expect(await harness.channel.calls.next() == .forget(Self.server.target, id: "t1"))
        harness.bridge.close()
        // Await any close-time forget, so a second one can't land after the check.
        await harness.bridge.closeForget?.value
        #expect(harness.bridge.closeForget == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func detachClosesTheStreamOnly() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        harness.bridge.detach()
        #expect(await open.handle.closed.next() == true)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func dropSchedulesReconnectOnTheClock() async throws {
        let harness = Harness()
        harness.channel.reply(Self.listing([Self.info()]))
        let first = try await harness.start()
        first.events(.frame(.replay(Data("a".utf8))))
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        harness.sink.reset()
        second.events(.frame(.replay(Data("b".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("b".utf8))])
    }

    @Test func backoffDoublesAndCaps() async throws {
        let harness = Harness()
        var open = try await harness.start()
        let expected: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)]
        for (index, delay) in expected.enumerated() {
            open.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
            #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: index + 1))
            #expect(await harness.clock.waitForSleepers(1))
            #expect(await harness.clock.advance(by: delay - .milliseconds(1)) == 0)
            #expect(await harness.clock.advance(by: .milliseconds(1)) == 1)
            open = try await harness.nextOpen()
        }
    }

    @Test func liveResetsBackoff() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        second.events(.frame(.replayEnd))
        second.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
        #expect(harness.bridge.snapshot.connection == .reconnecting(attempt: 1))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
    }

    @Test(arguments: [
        (GatewayStreamEnded.Reason.gone, RemoteStopReason.gone),
        (.refused("observe only"), .refused("observe only")),
        (.failed(.notPaired(pin: "aa")), .notPaired),
        (.failed(.belfry(.http(status: 404, message: "no terminal"))), .gone),
        (.failed(.belfry(.http(status: 409, message: "not permitted"))), .refused("not permitted")),
    ])
    func stopReasonsStopRetries(reason: GatewayStreamEnded.Reason, expected: RemoteStopReason) async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.ended(reason, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(expected))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func formerControllerReattachesAsObserverWhenSomeoneElseControls() async throws {
        let harness = Harness()
        harness.channel.reply(Self.listing([Self.info(controller: "MacBook Pro")]))
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
    }

    @Test func retryNowSkipsTheDelay() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.ended(.failed(.gatewayUnavailable(reason: "closed")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        harness.bridge.retryNow()
        let second = try await harness.nextOpen()
        #expect(second.terminalID == "t1")
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func createThenAttachesAsController() async throws {
        let harness = Harness(request: .create(workingDirectory: "/srv", command: nil, labels: ["k": "v"]))
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 100, rows: 30)
        harness.channel.reply { call in
            if case .create = call { return .success(.created(created, usage: nil)) }
            return .success(.done)
        }
        let open = try await harness.start()
        guard case .create(let target, let body)? = await harness.channel.calls.next() else {
            Issue.record("expected a create")
            return
        }
        #expect(target == Self.server.target)
        #expect(body.columns == 100 && body.rows == 30)
        #expect(body.workingDirectory == "/srv")
        #expect(Self.withoutCreateID(body.labels) == ["k": "v"])
        #expect(body.purpose == .interactive)
        #expect(open.terminalID == "new1")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.terminalID == "new1")
    }

    @Test(arguments: ServiceNames.Variant.allCases)
    func createSendsClientName(variant: ServiceNames.Variant) async throws {
        let harness = Harness(request: .create(workingDirectory: nil, command: nil, labels: [:]), clientName: BelfryTerminalTags.clientName(for: variant))
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        harness.channel.reply { call in
            if case .create = call { return .success(.created(created, usage: nil)) }
            return .success(.done)
        }
        _ = try await harness.start()
        guard case .create(_, let body)? = await harness.channel.calls.next() else {
            Issue.record("expected a create")
            return
        }
        #expect(body.client == (variant == .prod ? "batty" : "batty-beta"))
        #expect(body.tags.isEmpty)
    }

    @Test func createSendsTheRequestsTags() async throws {
        let harness = Harness(request: .create(workingDirectory: nil, command: nil, labels: ["batty.project": "p1"], tags: ["project.x"]))
        let created = TerminalInfo(id: "new1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        harness.channel.reply { call in
            if case .create = call { return .success(.created(created, usage: nil)) }
            return .success(.done)
        }
        _ = try await harness.start()
        guard case .create(_, let body)? = await harness.channel.calls.next() else {
            Issue.record("expected a create")
            return
        }
        #expect(body.tags == ["project.x"])
        #expect(Self.withoutCreateID(body.labels) == ["batty.project": "p1"])
        #expect(body.client == "batty")
    }

    @Test func createFailureStopsWithoutRetry() async throws {
        let harness = Harness(request: .create(workingDirectory: nil, command: nil, labels: [:]))
        harness.channel.reply { _ in .failure(.belfry(.http(status: 400, message: "bad dir"))) }
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        let state = await harness.state { if case .stopped = $0 { true } else { false } }
        #expect(state == .stopped(.createFailed(.belfry(.http(status: 400, message: "bad dir")))))
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func staleGenerationEventsAreIgnored() async throws {
        let harness = Harness()
        let first = try await harness.start()
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        first.events(.frame(.replay(Data("old".utf8))))
        first.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard])
    }

    // MARK: - Stale frames inside the generation window (#0844)

    /// Starts a live-or-not stream whose next event passes the gate and then
    /// finds the stream invalidated, as an attach starting in that window would.
    private func staleWindow(replayDone: Bool) async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness()
        let open = try await harness.start()
        if replayDone {
            open.events(.frame(.replayEnd))
            #expect(await open.handle.sent.next() == .resize(Self.grid))
        }
        let bridge = harness.bridge
        bridge.afterEventGateForTesting = { [weak bridge] in
            bridge?.afterEventGateForTesting = nil
            bridge?.invalidateStreamForTesting()
        }
        return (harness, open)
    }

    @Test func staleReplayEndInsideTheGenerationWindowIsDropped() async throws {
        let (harness, open) = try await staleWindow(replayDone: false)
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.connection == .connecting)
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(open.handle.sent.buffered.isEmpty)
    }

    @Test func staleRoleFrameInsideTheGenerationWindowIsDropped() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        open.events(.frame(.role(.observer)))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func staleExitedInsideTheGenerationWindowIsDropped() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 5)))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(!harness.sink.calls.contains(.finish(0)))
    }

    @Test func staleGoneEndDoesNotStop() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        open.events(.ended(.gone, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func staleFinishedEndSchedulesNoRetry() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        open.events(.ended(.finished, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func staleControlledEndOpensNoObserverStream() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        open.events(.ended(.controlled, terminal: nil))
        // A fallback would have dropped this stream's handle and replay.
        harness.bridge.handleWrite(Data("x".utf8))
        #expect(open.handle.sent.buffered == [.sequencedInput(seq: 1, Data("x".utf8))])
    }

    @Test func staleOutputDoesNotReachTheSink() async throws {
        let (harness, open) = try await staleWindow(replayDone: true)
        harness.sink.reset()
        open.events(.frame(.output(Data("old".utf8))))
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func staleReplayIsNotFedIntoTheNextStreamsReplay() async throws {
        let harness = Harness()
        let open = try await harness.start()
        let bridge = harness.bridge
        bridge.afterEventGateForTesting = { [weak bridge] in
            bridge?.afterEventGateForTesting = nil
            bridge?.attachNowForTesting(role: .controller)
        }
        open.events(.frame(.replay(Data("old".utf8))))
        let next = try #require(await harness.channel.opens.next())
        next.events(.frame(.replay(Data("new".utf8))))
        next.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("new".utf8))])
    }

    @Test func snapshotSequenceIncreasesWithEverySnapshot() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.metadata(TerminalMetadata(title: "vim"))))
        open.events(.frame(.role(.observer)))
        let sequences = harness.states.buffered.map(\.sequence)
        #expect(sequences.count == 3)
        #expect(sequences == sequences.sorted())
        #expect(Set(sequences).count == sequences.count)
        #expect(sequences.allSatisfy { $0 > 0 })
        #expect(harness.bridge.snapshot.sequence > sequences.last ?? 0)
    }

    @Test func unreachableGatewayRetries() async throws {
        let harness = Harness()
        harness.channel.setStatus(.unavailable("no helper"))
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .reconnecting(attempt: 1) } != nil)
        #expect(await harness.clock.waitForSleepers(1))
        harness.channel.setStatus(.connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().terminalID == "t1")
    }

    // MARK: - Restore (#0847)

    /// Created by this Mac's key and this app's client by default, so it's own.
    static func info(
        _ id: String = "t1", controller: String? = nil, controlledBy: TerminalCreator? = nil, state: TerminalState = .running,
        creator: TerminalCreator? = .device(name: "This Mac", keyHash: ackKeyHash), client: String? = "batty", stream: String? = nil
    ) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, controlledBy: controlledBy, state: state,
            creator: creator, client: client, controllerStream: stream)
    }

    /// The hello ack's key pin in `FakeRemoteChannel`: this Mac's device key hash.
    static let ackKeyHash = "abc"

    /// Answers `.terminals` with `terminals` and `.info` with a server offering `capabilities`.
    static func serving(_ terminals: [TerminalInfo], capabilities: [String]?) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            switch call {
            case .terminals: .success(.terminals(terminals))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: server.pin, capabilities: capabilities)))
            default: .success(.done)
            }
        }
    }

    static let offered = [ServerCapability.streamIfUncontrolled]

    static func listing(_ terminals: [TerminalInfo]) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            if case .terminals = call { return .success(.terminals(terminals)) }
            return .success(.done)
        }
    }

    static func isList(_ call: GatewayCall?) -> Bool {
        if case .terminals(let target, let labels)? = call { return target == server.target && labels.isEmpty }
        return false
    }

    @Test func restoreWaitsForTheFirstResize() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info()]))
        harness.bridge.start()
        #expect(harness.bridge.pendingAttach == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
        harness.bridge.handleResize(Self.grid)
        #expect(Self.isList(await harness.channel.calls.next()))
        _ = try await harness.nextOpen()
    }

    @Test func restoreAsControllerWhenNoOneControls() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info("other"), Self.info()]))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.terminalID == "t1")
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func restoreAsObserverWhenAnotherClientControlsKeepsTheSavedRole() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info(controller: "MacBook Pro")]))
        let open = try await harness.start()
        #expect(open.role == .observer)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func restoreSavedAsObserverNeverAttachesAsController() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .observer))
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
        #expect(!harness.channel.calls.buffered.contains { if case .info = $0 { true } else { false } })
    }

    // MARK: - Conditional attach (#0912)

    @Test func restoreSendsIfUncontrolledWhenTheServerOffersIt() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func restoreWithoutTheCapabilityAttachesAsControllerWithoutTheFlag() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.serving([Self.info()], capabilities: ["logs/1+macos"]))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        #expect(await harness.channel.calls.next(where: { if case .info = $0 { true } else { false } }) == .info(Self.server.target))
    }

    @Test func restoreWhenInfoFailsAttachesWithoutTheFlag() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply { call in
            switch call {
            case .terminals: .success(.terminals([Self.info()]))
            case .info: .failure(.transport(domain: NSURLErrorDomain, code: -1004, message: "down"))
            default: .success(.done)
            }
        }
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        #expect(harness.bridge.snapshot.connection == .connecting)
    }

    /// Restores with the capability offered; the conditional attach is refused with 4002.
    private func restoreRefusedWith4002() async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        let first = try await harness.start()
        #expect(first.role == .controller)
        #expect(first.ifUncontrolled)
        first.events(.ended(.controlled, terminal: nil))
        let second = try await harness.nextOpen()
        return (harness, second)
    }

    @Test func restoreRefusedWith4002OpensOneObserverRightAway() async throws {
        let (harness, second) = try await restoreRefusedWith4002()
        #expect(second.role == .observer)
        #expect(!second.ifUncontrolled)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        let connections = harness.states.buffered.map(\.connection)
        #expect(!connections.contains { if case .reconnecting = $0 { true } else { false } })
        #expect(!connections.contains { if case .stopped = $0 { true } else { false } })
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func restoreRefusedWith4002KeepsTheSavedControllerRole() async throws {
        let (harness, second) = try await restoreRefusedWith4002()
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func restoreTreatsItsOwnStaleControlAsFree() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        let mine = Self.info(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: Self.ackKeyHash))
        harness.channel.reply(Self.serving([mine], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
    }

    // MARK: - Streams with names, for a remote Tab of no Project (#1306)

    private static func heldByThisMac(_ stream: String?) -> TerminalInfo {
        info(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: ackKeyHash), stream: stream)
    }

    @Test(arguments: [RunMemberControlTests.ownStream, nil])
    func aDroppedTabGetsItsOwnControlBackAtOnce(stream: String?) async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply(Self.serving([Self.heldByThisMac(stream)], capabilities: Self.offered))
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
    }

    /// `belfry control --take` took it while the Tab was away.
    @Test func aDroppedTabTakesNothingFromAnotherProgram() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply(Self.serving([Self.heldByThisMac(RunMemberControlTests.otherStream)], capabilities: Self.offered))
        open.events(.ended(Self.lost, terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        #expect(harness.bridge.snapshot.control?.heldByOtherProgram == true && harness.bridge.snapshot.control?.heldByThisMac == false)
        #expect(harness.bridge.snapshot.observedSlot == nil)
        // The user still can.
        second.events(.frame(.replayEnd))
        harness.bridge.takeControl()
        let third = try await harness.nextOpen()
        #expect(third.role == .controller && !third.ifUncontrolled)
    }

    @Test func aRestoredTabLeavesAnotherProgramInControl() async throws {
        for (stream, role) in [(RunMemberControlTests.ownStream, TerminalRole.controller), (RunMemberControlTests.otherStream, .observer)] {
            let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
            harness.channel.reply(Self.serving([Self.heldByThisMac(stream)], capabilities: Self.offered))
            #expect(try await harness.start().role == role)
            // As for another Mac's control, a later launch asks again.
            #expect(harness.bridge.persistedRecord?.role == .controller)
        }
    }

    /// The Bell Feed's name for it: the server knows it only by this Mac's name.
    @Test func aDemotionByAnotherProgramNamesIt() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply(Self.serving([Self.heldByThisMac(RunMemberControlTests.otherStream)], capabilities: Self.offered))
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.demotion?.controllerName == "Another program on this Mac")
    }

    private static func control(_ stream: String?, key: String = ackKeyHash) -> StreamFrame {
        .control(TerminalControl(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: key), controllerStream: stream))
    }

    /// An attach that hung and was given up reached the server after the one that has control. When
    /// it is gone, nobody has control, and the Tab must not go on watching.
    @Test(arguments: [true, false])
    func aLateAttachOfThisTabLeavesItInControl(replayWasDone: Bool) async throws {
        let harness = Harness(controls: RemoteControlRegistry())
        let open = try await harness.start()
        if replayWasDone { open.events(.frame(.replayEnd)) }
        harness.channel.reply(Self.serving([Self.heldByThisMac(RunMemberControlTests.ownStream)], capabilities: Self.offered))
        open.events(.frame(.role(.observer)))
        open.events(.frame(Self.control(RunMemberControlTests.ownStream)))
        #expect(harness.channel.opens.buffered.isEmpty)
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        open.events(.frame(.control(.uncontrolled)))
        let second = try await harness.nextOpen()
        #expect(second.role == .controller && second.ifUncontrolled)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    /// Everybody else keeps what they took, also when they let go.
    @Test func onlyALateStreamOfThisAppGivesControlBack() async throws {
        let own = RunMemberControlTests.ownStream
        let takers: [[StreamFrame]] = [
            [Self.control(RunMemberControlTests.otherStream)], [Self.control(nil)], [Self.control(own, key: "other")],
            // Somebody took it from the late stream.
            [Self.control(own), Self.control(nil, key: "other")],
        ]
        for frames in takers {
            let harness = Harness(controls: RemoteControlRegistry())
            let open = try await harness.start()
            open.events(.frame(.replayEnd))
            harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
            open.events(.frame(.role(.observer)))
            frames.forEach { open.events(.frame($0)) }
            open.events(.frame(.control(.uncontrolled)))
            await harness.bridge.pendingAttach?.value
            #expect(harness.channel.opens.buffered.isEmpty)
            #expect(harness.bridge.snapshot.connection == .live(.observer))
        }
    }

    @Test func controlTakenByAnotherTabHereIsNotTakenBack() async throws {
        let controls = RemoteControlRegistry()
        let harness = Harness(controls: controls)
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        let tabHere = FakeControlHolder(Self.claim("t1"))
        controls.register(tabHere)
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        open.events(.frame(.role(.observer)))
        open.events(.frame(Self.control(RunMemberControlTests.ownStream)))
        open.events(.frame(.control(.uncontrolled)))
        await harness.bridge.pendingAttach?.value
        #expect(harness.channel.opens.buffered.isEmpty)
        withExtendedLifetime(tabHere) {}
    }

    @Test func restoreNeverTreatsANameMatchAsItsOwnControl() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        let other = Self.info(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: "other"))
        harness.channel.reply(Self.serving([other], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func restoreTreatsControllerWithoutControlledByAsHeld() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.serving([Self.info(controller: "x")], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .observer)
    }

    @Test func restoreAfterAListing403KeepsTheSavedControllerRole() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply { _ in .failure(.belfry(.http(status: 403, message: "not permitted"))) }
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func reattachClearsTheKeptControllerRole() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info(controller: "MacBook Pro")]))
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        harness.bridge.reattach(role: .observer)
        _ = try await harness.nextOpen()
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func runtimeDemotionStillSavesAsObserver() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        open.events(.frame(.role(.observer)))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func controlledEndIsClassifiedAsObserve() {
        #expect(RemoteStopReason.classify(.controlled) == .observe)
    }

    @Test func restoreOfAMissingTerminalStopsAsGoneWithoutOpeningAStream() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info("other")]))
        harness.bridge.setOnScreen(true)
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .stopped(.gone) } != nil)
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
        #expect(harness.bridge.persistedRecord == nil)
    }

    /// A restored Tab whose terminal ended, once it has read the last output
    /// and with no call left in the mailbox.
    private func restoreExited(savedRole: TerminalRole) async -> Harness {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: savedRole))
        harness.channel.reply { call in
            switch call {
            case .terminals: .success(.terminals([Self.info(state: .exited(code: 3))]))
            case .rawOutput: .success(.rawOutput(GatewayRawOutput(bytes: Data("bye\r\n".utf8), truncated: false)))
            default: .success(.done)
            }
        }
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        _ = await harness.state { $0 == .ended(exitCode: 3) }
        await harness.bridge.pendingEndedOutput?.value
        #expect(Self.isList(await harness.channel.calls.next()))
        while !harness.channel.calls.buffered.isEmpty { _ = await harness.channel.calls.next() }
        return harness
    }

    @Test func restoreOfAnExitedTerminalEndsWithoutAttachingOrFinishing() async throws {
        let harness = await restoreExited(savedRole: .controller)
        #expect(harness.bridge.snapshot.connection == .ended(exitCode: 3))
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(!harness.sink.calls.contains(.finish(3)))
        #expect(harness.bridge.persistedRecord?.role == .controller, "nobody has seen it")
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
    }

    @Test func closingARestoredExitedControllerTabForgets() async throws {
        let harness = await restoreExited(savedRole: .controller)
        harness.bridge.close()
        #expect(await harness.channel.calls.next() == .forget(Self.server.target, id: "t1"))
    }

    @Test func closingARestoredExitedObserverTabDoesNotForget() async throws {
        let harness = await restoreExited(savedRole: .observer)
        harness.bridge.close()
        await harness.bridge.closeForget?.value
        #expect(harness.bridge.closeForget == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func restoreOnAnUnpairedServerStopsNotPairedWithoutRetry() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply { _ in .failure(.notPaired(pin: "aa11bb22cc33")) }
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .stopped(.notPaired) } != nil)
        #expect(Self.isList(await harness.channel.calls.next()))
        #expect(harness.clock.pendingCount == 0)
        #expect(await harness.clock.advance(by: .seconds(60)) == 0)
        #expect(harness.channel.calls.buffered.isEmpty)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func restoreProbeFailureRetriesAndProbesAgain() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply { _ in .failure(.transport(domain: NSURLErrorDomain, code: -1004, message: "down")) }
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .reconnecting(attempt: 1) } != nil)
        #expect(Self.isList(await harness.channel.calls.next()))
        #expect(harness.channel.opens.buffered.isEmpty)
        harness.channel.reply(Self.listing([Self.info(controller: "Mac Studio")]))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(Self.isList(await harness.channel.calls.next()))
        let open = try await harness.nextOpen()
        #expect(open.role == .observer)
    }

    @Test func restoreProbeNotPermittedAttachesAsObserver() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply { _ in .failure(.belfry(.http(status: 403, message: "not permitted"))) }
        let open = try await harness.start()
        #expect(open.role == .observer)
    }

    /// Every automatic controller reconnect after live asks the server again (#0846).
    @Test func restoredTabProbesAgainOnAControllerReconnect() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info()]))
        let first = try await harness.start()
        #expect(Self.isList(await harness.channel.calls.next()))
        #expect(await harness.channel.calls.next() == .info(Self.server.target))
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(Self.isList(await harness.channel.calls.next()))
    }

    @Test func persistedRecordIsNilWithoutATerminalIDOrAfterGone() async throws {
        let creating = Harness(request: .create(workingDirectory: nil, command: nil, labels: [:]))
        #expect(creating.bridge.persistedRecord == nil)
        let harness = Harness(request: .attach(terminalID: "t1", role: .controller))
        #expect(harness.bridge.persistedRecord?.terminalID == "t1")
        #expect(harness.bridge.persistedRecord?.role == .controller)
        let open = try await harness.start()
        harness.bridge.setOnScreen(true)
        open.events(.ended(.gone, terminal: nil))
        #expect(harness.bridge.persistedRecord == nil)
    }

    /// Shown before, but not when it ended.
    @Test func anEndBehindAnotherTabKeepsTheRecord() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.bridge.setOnScreen(true)
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.bridge.setOnScreen(false)
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))
        #expect(harness.bridge.persistedRecord?.terminalID == "t1")
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
    }

    /// Its Tab closes by itself, so it doesn't come back.
    @Test func aControllersExitKeepsNoRecord() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))
        #expect(harness.sink.calls.contains(.finish(0)))
        #expect(harness.bridge.persistedRecord == nil)
    }

    @Test func attachedClientsReadsListedTerminal() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply { call in
            guard case .terminals = call else { return .success(.done) }
            return .success(.terminals([TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: "me", observerCount: 2)]))
        }
        #expect(await harness.bridge.attachedClients() == 2)
    }

    @Test func attachedClientsNilWhenListFails() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply { _ in .failure(.other("offline")) }
        #expect(await harness.bridge.attachedClients() == nil)
        harness.channel.reply { _ in .success(.terminals([])) }
        #expect(await harness.bridge.attachedClients() == nil)
    }

    /// Live and positioned, so a plain reattach would ask from the offset reached.
    private func liveWithPosition(_ harness: Harness) async throws -> FakeRemoteChannel.Open {
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        return open
    }

    @Test func unattachedOutputPastCapReattachesOnSurfaceAttach() async throws {
        let harness = Harness()
        let open = try await liveWithPosition(harness)
        open.events(.frame(.output(Data(count: RemoteTerminalBridge.detachedOutputCap + 1))))
        harness.sink.reset()
        harness.bridge.surfaceAttached()
        let second = try await harness.nextOpen()
        #expect(second.since == 0)
        #expect(second.role == .controller)
        second.events(.frame(.replay(Data("y".utf8))))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("y".utf8))])
        // Once only.
        let before = harness.bridge.pendingAttach
        harness.bridge.surfaceAttached()
        #expect(harness.bridge.pendingAttach == before)
    }

    @Test func unattachedOutputUnderCapDoesNotReattach() async throws {
        let harness = Harness()
        let open = try await liveWithPosition(harness)
        open.events(.frame(.output(Data(count: RemoteTerminalBridge.detachedOutputCap))))
        let before = harness.bridge.pendingAttach
        harness.bridge.surfaceAttached()
        #expect(harness.bridge.pendingAttach == before)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func outputAfterAttachNeverReattaches() async throws {
        let harness = Harness()
        let open = try await liveWithPosition(harness)
        harness.bridge.surfaceAttached()
        open.events(.frame(.output(Data(count: RemoteTerminalBridge.detachedOutputCap + 1))))
        let before = harness.bridge.pendingAttach
        harness.bridge.surfaceAttached()
        #expect(harness.bridge.pendingAttach == before)
        #expect(harness.channel.opens.buffered.isEmpty)
    }
}

// MARK: - Project slots (#0855)

nonisolated extension RemoteTerminalBridgeTests {
    /// The device call's key hash: this Mac's key, the same one the hello
    /// ack reports, so a slot's reconnect probe sees the terminal as own.
    static let myKey = ackKeyHash

    /// Every create also has a label that names it.
    static func withoutCreateID(_ labels: [String: String]) -> [String: String] { labels.filter { $0.key != RemoteSentCreate.label } }

    static let slot = ProjectSlotRequest(projectID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, paneIndex: 1, tabIndex: 0, workingDirectory: "~/Developer/Batty/src")

    static func slotInfo(_ id: String, creatorKey: String? = myKey, client: String? = "batty", controller: String? = nil, state: TerminalState = .running, created: TimeInterval = 0, labels: [String: String] = slot.labels) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: created), columns: 80, rows: 24,
            controller: controller, state: state,
            creator: creatorKey.map { .device(name: "Mac", keyHash: $0) }, client: client, labels: labels)
    }

    static func slotHarness(_ list: [TerminalInfo], created: TerminalInfo? = nil, capabilities: [String]? = nil, controls: RemoteControlRegistry? = nil, slot: ProjectSlotRequest = slot, clientName: String = BelfryTerminalTags.clientName(for: .prod)) -> Harness {
        let harness = Harness(request: .projectSlot(slot), controls: controls, clientName: clientName)
        harness.channel.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: myKey, permissions: ["controlOwn", "observeOthers"])))
            case .terminals: .success(.terminals(list))
            case .create: created.map { .success(.created($0, usage: nil)) } ?? .success(.done)
            case .info: capabilities.map { .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: server.pin, capabilities: $0))) } ?? .success(.done)
            default: .success(.done)
            }
        }
        return harness
    }

    @Test func projectSlotLabelsNameTheProjectAndSlot() {
        #expect(Self.slot.labels == ["batty.project": "11111111-2222-3333-4444-555555555555", "batty.slot": "1.0"])
    }

    @Test func projectSlotReconnectsToThisMacsRunningTerminal() async throws {
        let harness = Self.slotHarness([Self.slotInfo("old", created: 1), Self.slotInfo("mine", created: 5)])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        guard case .terminals(_, let labels)? = await harness.channel.calls.next(where: { if case .terminals = $0 { true } else { false } }) else {
            Issue.record("expected a labeled terminal list")
            return
        }
        #expect(labels == Self.slot.labels)
    }

    @Test func projectSlotObservesWhenAnotherClientControls() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine", controller: "MacBook Pro")])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
    }

    @Test func projectSlotTreatsControlByThisMacsKeyAsItsOwn() async throws {
        let controlled = TerminalInfo(
            id: "mine", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: "Mac", controlledBy: .device(name: "Mac", keyHash: Self.myKey),
            creator: .device(name: "Mac", keyHash: Self.myKey), labels: Self.slot.labels)
        let harness = Self.slotHarness([controlled])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
    }

    @Test func projectSlotObservesAnotherDevicesTerminal() async throws {
        let harness = Self.slotHarness([Self.slotInfo("theirs", creatorKey: "ffee")])
        let open = try await harness.start()
        #expect(open.terminalID == "theirs")
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
    }

    static func localSlotInfo(_ id: String, client: String = "batty", created: TimeInterval = 0) -> TerminalInfo {
        var info = slotInfo(id, client: client, created: created)
        info.creator = .local(client: client)
        return info
    }

    /// A program on the server copied the labels and uses this app's name.
    /// The server refuses it to a controller, which would stop the Tab.
    @Test func anOwnTerminalWinsOverANewerLocalOneInASlot() async throws {
        let harness = Self.slotHarness([Self.localSlotInfo("local", created: 9), Self.slotInfo("mine", created: 1)])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
    }

    @Test func anotherDevicesTerminalWinsOverANewerLocalOne() async throws {
        let harness = Self.slotHarness([Self.localSlotInfo("local", created: 9), Self.slotInfo("theirs", creatorKey: "ffee", created: 1)])
        let open = try await harness.start()
        #expect(open.terminalID == "theirs")
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.observedSlot?.origin == .device(name: "Mac"))
    }

    /// One the server doesn't name a creator for is its own user's.
    @Test(arguments: [TerminalCreator.local(client: "batty"), .local(client: "belfry"), .unknown(type: "relay"), nil])
    func onlyADevicesTerminalFillsAnEmptySlot(creator: TerminalCreator?) async throws {
        var copied = Self.slotInfo("copied")
        copied.creator = creator
        let harness = Self.slotHarness([copied], created: Self.slotInfo("new1"))
        let open = try await harness.start()
        #expect(open.terminalID == "new1")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .created)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func projectSlotCreatesWithLabelsWhenNoneMatch() async throws {
        let other = Self.slotInfo("elsewhere", labels: ["batty.project": "other", "batty.slot": "1.0"])
        let harness = Self.slotHarness([other], created: Self.slotInfo("new1"))
        let open = try await harness.start()
        #expect(open.terminalID == "new1")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .created)
        guard case .create(_, let body)? = await harness.channel.calls.next(where: { if case .create = $0 { true } else { false } }) else {
            Issue.record("expected a create")
            return
        }
        #expect(Self.withoutCreateID(body.labels) == Self.slot.labels)
        #expect(body.workingDirectory == "~/Developer/Batty/src")
    }

    static let taggedSlot = ProjectSlotRequest(projectID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, paneIndex: 1, tabIndex: 0, workingDirectory: "~/Developer/Batty/src", projectName: "Batty App")

    @Test func projectSlotCreateSendsClientNameAndProjectTag() async throws {
        #expect(Self.taggedSlot.labels == Self.slot.labels)
        let other = Self.slotInfo("elsewhere", labels: ["batty.project": "other", "batty.slot": "1.0"])
        let harness = Self.slotHarness([other], created: Self.slotInfo("new1"), slot: Self.taggedSlot, clientName: "batty-beta")
        _ = try await harness.start()
        #expect(harness.bridge.snapshot.slotResolution == .created)
        guard case .create(_, let body)? = await harness.channel.calls.next(where: { if case .create = $0 { true } else { false } }) else {
            Issue.record("expected a create")
            return
        }
        #expect(body.client == "batty-beta")
        #expect(body.tags == ["project.batty-app"])
        #expect(Self.withoutCreateID(body.labels) == Self.taggedSlot.labels)
    }

    @Test func projectSlotIgnoresExitedTerminals() async throws {
        let harness = Self.slotHarness([Self.slotInfo("done", state: .exited(code: 0))], created: Self.slotInfo("new1"))
        let open = try await harness.start()
        #expect(open.terminalID == "new1")
        #expect(harness.bridge.snapshot.slotResolution == .created)
    }

    @Test func projectSlotNotPairedStopsWithNotPaired() async throws {
        let harness = Harness(request: .projectSlot(Self.slot))
        harness.channel.reply { _ in .failure(.notPaired(pin: "aa11bb22cc33")) }
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .stopped(.notPaired) } != nil)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func projectSlotLooksAgainWhenTheGatewayIsUnreachable() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")])
        harness.channel.setStatus(.unavailable("no helper"))
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .reconnecting(attempt: 1) } != nil)
        #expect(await harness.clock.waitForSleepers(1))
        harness.channel.setStatus(.connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().terminalID == "mine")
    }
}

// MARK: - Tabs here holding control (#0913)

nonisolated extension RemoteTerminalBridgeTests {
    static func ownControlled(_ id: String = "mine") -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: "Mac", controlledBy: .device(name: "Mac", keyHash: myKey),
            creator: .device(name: "Mac", keyHash: myKey), labels: slot.labels)
    }

    static func claim(_ terminalID: String, pin: String = server.pin, restoring: Bool = false) -> RemoteControlClaim {
        RemoteControlClaim(pin: pin, terminalID: terminalID, restoring: restoring)
    }

    @Test func projectSlotObservesWhenATabHereControlsItsTerminal() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Self.claim("mine"))
        controls.register(tabHere)
        let harness = Self.slotHarness([Self.ownControlled()], controls: controls)
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
        #expect(harness.channel.opens.buffered.isEmpty)
        withExtendedLifetime(tabHere) {}
    }

    @Test func projectSlotObservesWhenATabHereIsTakingControlOfAFreeTerminal() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Self.claim("mine", restoring: true))
        controls.register(tabHere)
        let harness = Self.slotHarness([Self.slotInfo("mine")], controls: controls)
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
        withExtendedLifetime(tabHere) {}
    }

    @Test func projectSlotTakesItsOwnStaleControlWhenNoTabHereHoldsIt() async throws {
        let controls = RemoteControlRegistry()
        let harness = Self.slotHarness([Self.ownControlled()], controls: controls)
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        #expect(harness.bridge.controlClaim == Self.claim("mine"))
    }

    @Test func projectSlotIgnoresATabHereOnAnotherServer() async throws {
        let controls = RemoteControlRegistry()
        let tabHere = FakeControlHolder(Self.claim("mine", pin: "ffee"))
        controls.register(tabHere)
        let harness = Self.slotHarness([Self.ownControlled()], controls: controls)
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        withExtendedLifetime(tabHere) {}
    }

    @Test func twoSlotsResolvingTogetherGiveOneController() async throws {
        let controls = RemoteControlRegistry()
        let first = Self.slotHarness([Self.ownControlled()], controls: controls)
        let second = Self.slotHarness([Self.ownControlled()], controls: controls)
        first.bridge.start()
        second.bridge.start()
        first.bridge.handleResize(Self.grid)
        second.bridge.handleResize(Self.grid)
        let roles = [try await first.nextOpen().role, try await second.nextOpen().role]
        #expect(roles.filter { $0 == .controller }.count == 1)
        #expect(roles.filter { $0 == .observer }.count == 1)
        let resolutions = [first.bridge.snapshot.slotResolution, second.bridge.snapshot.slotResolution]
        #expect(resolutions.contains(.reconnected) && resolutions.contains(.observing))
    }

    /// Before the registry lets anyone else decide, the slot has already
    /// committed its claim; a commit made after the lock is released would
    /// leave a window in which a second slot sees no claim.
    @Test func projectSlotCommitsItsClaimBeforeTheRegistryLockIsReleased() async throws {
        let controls = RemoteControlRegistry()
        let harness = Self.slotHarness([Self.ownControlled()], controls: controls)
        let seen = LockedSlotSnapshots()
        let bridge = harness.bridge
        controls.afterDecideForTesting = { [weak bridge] in
            guard let snapshot = bridge?.snapshot else { return }
            seen.append(snapshot.slotResolution, snapshot.terminalID)
        }
        let open = try await harness.start()
        #expect(open.role == .controller)
        let decisions = seen.values
        #expect(decisions.count == 1)
        #expect(decisions.first?.resolution == .reconnected)
        #expect(decisions.first?.terminalID == "mine")
    }

    @Test func restoreWithTheRegistryStillTakesBackItsOwnStaleControl() async throws {
        let controls = RemoteControlRegistry()
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller), controls: controls)
        #expect(controls.holdersForTesting == [ObjectIdentifier(harness.bridge)])
        let mine = Self.info(controller: "This Mac", controlledBy: .device(name: "This Mac", keyHash: Self.ackKeyHash))
        harness.channel.reply(Self.serving([mine], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
    }

    @Test func twoRestoredControllerTabsForOneTerminalGiveTheFirstControl() async throws {
        let controls = RemoteControlRegistry()
        let first = Harness(request: .restore(terminalID: "t1", savedRole: .controller), controls: controls)
        let second = Harness(request: .restore(terminalID: "t1", savedRole: .controller), controls: controls)
        // Both begin, and wait out a gateway that isn't connected yet, so
        // both are restoring when they probe; the later one probes first.
        for harness in [second, first] {
            harness.channel.setStatus(.unavailable("no helper"))
            harness.channel.reply(Self.listing([Self.info()]))
            harness.bridge.start()
            harness.bridge.handleResize(Self.grid)
            #expect(await harness.state { $0 == .reconnecting(attempt: 1) } != nil)
            #expect(await harness.clock.waitForSleepers(1))
            harness.channel.setStatus(.connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey)))
        }
        #expect(first.bridge.controlClaim == Self.claim("t1", restoring: true))
        #expect(second.bridge.controlClaim == Self.claim("t1", restoring: true))
        #expect(await second.clock.advance(by: .seconds(1)) == 1)
        let secondOpen = try await second.nextOpen()
        #expect(await first.clock.advance(by: .seconds(1)) == 1)
        let firstOpen = try await first.nextOpen()
        #expect(firstOpen.role == .controller)
        #expect(secondOpen.role == .observer)
        #expect(second.bridge.persistedRecord?.role == .observer)
        #expect(first.bridge.persistedRecord?.role == .controller)
    }

    @Test func restoreObservesWhenALiveTabHereControlsTheTerminal() async throws {
        let controls = RemoteControlRegistry()
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller), controls: controls)
        let liveTab = FakeControlHolder(Self.claim("t1"))
        controls.register(liveTab)
        harness.channel.reply(Self.serving([Self.info()], capabilities: Self.offered))
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(!open.ifUncontrolled)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
        #expect(!harness.channel.calls.buffered.contains { if case .info = $0 { true } else { false } })
        withExtendedLifetime(liveTab) {}
    }

    @Test func unbegunRestoredTabDoesNotHoldControl() async throws {
        let controls = RemoteControlRegistry()
        let hidden = Harness(request: .restore(terminalID: "mine", savedRole: .controller), controls: controls)
        hidden.bridge.start()
        #expect(hidden.bridge.controlClaim == nil)
        let harness = Self.slotHarness([Self.ownControlled()], controls: controls)
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
    }

    // MARK: Conditional slot attach

    @Test func reconnectedSlotAttachesIfUncontrolledWhenOffered() async throws {
        let harness = Self.slotHarness([Self.ownControlled()], capabilities: Self.offered)
        let open = try await harness.start()
        #expect(open.role == .controller)
        #expect(open.ifUncontrolled)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func reconnectedSlotRefusedWith4002ObservesRightAway() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")], capabilities: Self.offered)
        let first = try await harness.start()
        #expect(first.ifUncontrolled)
        first.events(.ended(.controlled, terminal: nil))
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        #expect(!second.ifUncontrolled)
        #expect(harness.clock.pendingCount == 0)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        let connections = harness.states.buffered.map(\.connection)
        #expect(!connections.contains { if case .reconnecting = $0 { true } else { false } })
        #expect(!connections.contains { if case .stopped = $0 { true } else { false } })
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func reconnectedSlotWithoutTheCapabilityAttachesPlainly() async throws {
        let without = Self.slotHarness([Self.slotInfo("mine")], capabilities: ["logs/1+macos"])
        let open = try await without.start()
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        #expect(await without.channel.calls.next(where: { if case .info = $0 { true } else { false } }) == .info(Self.server.target))

        let failing = Harness(request: .projectSlot(Self.slot))
        failing.channel.reply { call in
            switch call {
            case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: Self.myKey, permissions: ["controlOwn"])))
            case .terminals: .success(.terminals([Self.slotInfo("mine")]))
            case .info: .failure(.transport(domain: NSURLErrorDomain, code: -1004, message: "down"))
            default: .success(.done)
            }
        }
        let plain = try await failing.start()
        #expect(plain.role == .controller)
        #expect(!plain.ifUncontrolled)
    }

    @Test func createdSlotAttachesPlainly() async throws {
        let harness = Self.slotHarness([], created: Self.slotInfo("new1"), capabilities: Self.offered)
        let open = try await harness.start()
        #expect(open.terminalID == "new1")
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        #expect(!harness.channel.calls.buffered.contains { if case .info = $0 { true } else { false } })
    }

    /// The reconnect's probe, not the slot rule, decides the flag (#0846).
    @Test func reconnectedSlotReconnectsIfUncontrolledAfterItsFirstReplay() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")], capabilities: Self.offered)
        let first = try await harness.start()
        #expect(first.ifUncontrolled)
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .controller)
        #expect(second.ifUncontrolled)
    }
}

nonisolated struct RemoteAttachRoleTests {
    private func info(controller: String?, controlledBy: TerminalCreator? = nil, stream: String? = nil) -> TerminalInfo {
        TerminalInfo(id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, controlledBy: controlledBy,
                     controllerStream: stream)
    }

    @Test func controllerWhenNoneHoldsControl() {
        #expect(RemoteAttachRole.choose(preferred: .controller, info: info(controller: nil), myKeyHash: "k", myClient: "batty") == .controller)
    }

    @Test func observerWhenAnotherHoldsControl() {
        #expect(RemoteAttachRole.choose(preferred: .controller, info: info(controller: "MacBook Pro"), myKeyHash: "k", myClient: "batty") == .observer)
    }

    @Test func preferredObserverStaysObserver() {
        #expect(RemoteAttachRole.choose(preferred: .observer, info: info(controller: nil), myKeyHash: "k", myClient: "batty") == .observer)
    }

    @Test func controlByThisMacsKeyIsMine() {
        let mine = info(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: "k"))
        #expect(RemoteAttachRole.control(of: mine, myKeyHash: "k", myClient: "batty") == .mine)
        #expect(RemoteAttachRole.choose(preferred: .controller, info: mine, myKeyHash: "k", myClient: "batty") == .controller)
    }

    @Test func aStreamsNameTellsThisAppFromAnotherProgram() {
        let key = TerminalCreator.device(name: "Mac", keyHash: "k")
        let own = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t", client: "batty"))
        let beta = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t", client: "batty-beta"))
        let other = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t2", client: "batty"))
        #expect(RemoteAttachRole.control(of: info(controller: "Mac", controlledBy: key, stream: own), myKeyHash: "k", myClient: "batty") == .own)
        for name in [beta, other, UUID().uuidString.lowercased(), ""] {
            let held = info(controller: "Mac", controlledBy: key, stream: name)
            #expect(RemoteAttachRole.control(of: held, myKeyHash: "k", myClient: "batty") == .otherProgram)
            #expect(RemoteAttachRole.choose(preferred: .controller, info: held, myKeyHash: "k", myClient: "batty") == .observer)
        }
        // Only the key makes it this Mac's.
        let copied = info(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: "other"), stream: own)
        #expect(RemoteAttachRole.control(of: copied, myKeyHash: "k", myClient: "batty") == .held)
        #expect(RemoteAttachRole.control(of: info(controller: "Mac", controlledBy: key, stream: own), myKeyHash: nil, myClient: "batty") == .held)
    }

    @Test func aNameMatchIsNeverMine() {
        let other = info(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: "other"))
        #expect(RemoteAttachRole.control(of: other, myKeyHash: "k", myClient: "batty") == .held)
    }

    @Test func unknownKeyMakesAnyControllerHeld() {
        let controlled = info(controller: "Mac", controlledBy: .device(name: "Mac", keyHash: "k"))
        #expect(RemoteAttachRole.control(of: controlled, myKeyHash: nil, myClient: "batty") == .held)
        #expect(RemoteAttachRole.control(of: info(controller: nil), myKeyHash: nil, myClient: "batty") == .free)
    }
}

nonisolated final class LockedSlotSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(resolution: SlotResolution?, terminalID: String?)] = []

    func append(_ resolution: SlotResolution?, _ terminalID: String?) {
        lock.withLock { recorded.append((resolution, terminalID)) }
    }

    var values: [(resolution: SlotResolution?, terminalID: String?)] {
        lock.withLock { recorded }
    }
}

// MARK: - Start My Own (#0910)

nonisolated final class LockedTerminalIDs: @unchecked Sendable {
    let mailbox = AsyncMailbox<String?>()
    func callback() -> @Sendable (String?) -> Void {
        let mailbox = mailbox
        return { mailbox.put($0) }
    }
}

nonisolated extension RemoteTerminalBridgeTests {
    static func deviceSlotInfo(_ id: String, name: String, key: String, created: TimeInterval = 0, labels: [String: String] = slot.labels) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: created), columns: 80, rows: 24,
            creator: .device(name: name, keyHash: key), labels: labels)
    }

    static let theirs = deviceSlotInfo("theirs", name: "MacBook Pro", key: "ffee")
    static let observedTheirs = ObservedSlot(origin: .device(name: "MacBook Pro"), projectID: "11111111-2222-3333-4444-555555555555", slot: "1.0")

    /// Observes `theirs` live, so a later replay is not the first.
    static func observingTheirs(created: TerminalInfo? = slotInfo("own1"), createError: GatewayCallError? = nil, controls: RemoteControlRegistry? = nil) async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = slotHarness([theirs], created: created, controls: controls)
        if let createError {
            harness.channel.reply { call in
                switch call {
                case .device: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: myKey, permissions: ["controlOwn", "observeOthers"])))
                case .terminals: .success(.terminals([theirs]))
                case .create: .failure(createError)
                default: .success(.done)
                }
            }
        }
        let open = try await harness.start()
        open.events(.frame(.replay(Data("theirs".utf8))))
        open.events(.frame(.replayEnd))
        return (harness, open)
    }

    @Test func projectSlotPrefersThisMacsTerminalOverANewerOneFromAnotherDevice() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine", created: 1), Self.slotInfo("theirs", creatorKey: "ffee", created: 9)])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        #expect(harness.bridge.snapshot.observedSlot == nil)
    }

    @Test func projectSlotObservingAnotherDevicesTerminalReportsWhereItStarted() async throws {
        let harness = Self.slotHarness([Self.theirs])
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.observedSlot == Self.observedTheirs)
    }

    @Test func projectSlotObservingItsOwnControlledTerminalHasNoObservedSlot() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine", controller: "MacBook Pro")])
        let open = try await harness.start()
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
        #expect(harness.bridge.snapshot.observedSlot == nil)
    }

    /// A restored observer Tab on another device's slot terminal is not
    /// restored (#0943): it stops naming where the terminal started.
    @Test func restoredObserverOfAnotherDevicesSlotStopsNamingWhereItStarted() async throws {
        let harness = Harness(request: .restore(terminalID: "theirs", savedRole: .observer))
        harness.channel.reply(Self.listing([Self.theirs]))
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        #expect(await harness.state { $0 == .stopped(.notOwn(.device(name: "MacBook Pro"))) } != nil)
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func theNewTerminalOfStartOwnIsNotOver() async throws {
        let (harness, _) = try await Self.observingTheirs()
        harness.bridge.noteFoundOver()
        #expect(harness.bridge.givesUpPlace)
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        #expect(!harness.bridge.snapshot.isKnownOver)
        #expect(!harness.bridge.givesUpPlace)
    }

    @Test func startOwnCreatesWithTheSlotLabelsAndAttachesAsController() async throws {
        let (harness, _) = try await Self.observingTheirs()
        let ids = LockedTerminalIDs()
        harness.bridge.startOwn(Self.slot, onCreated: ids.callback())
        let open = try await harness.nextOpen()
        #expect(open.terminalID == "own1")
        #expect(open.role == .controller)
        #expect(!open.ifUncontrolled)
        guard case .create(_, let body)? = await harness.channel.calls.next(where: { if case .create = $0 { true } else { false } }) else {
            Issue.record("expected a create")
            return
        }
        #expect(Self.withoutCreateID(body.labels) == Self.slot.labels)
        #expect(body.workingDirectory == "~/Developer/Batty/src")
        let snapshot = harness.bridge.snapshot
        #expect(snapshot.slotResolution == .created)
        #expect(snapshot.observedSlot == nil)
        #expect(snapshot.terminalID == "own1")
    }

    @Test func startMyOwnRecreateSendsClientNameAndProjectTag() async throws {
        let (harness, _) = try await Self.observingTheirs()
        harness.bridge.startOwn(Self.taggedSlot, onCreated: LockedTerminalIDs().callback())
        _ = try await harness.nextOpen()
        guard case .create(_, let body)? = await harness.channel.calls.next(where: { if case .create = $0 { true } else { false } }) else {
            Issue.record("expected a create")
            return
        }
        #expect(body.client == "batty")
        #expect(body.tags == ["project.batty-app"])
        #expect(Self.withoutCreateID(body.labels) == Self.slot.labels)
    }

    @Test func startOwnCallsBackWithTheNewTerminalID() async throws {
        let (harness, _) = try await Self.observingTheirs()
        let ids = LockedTerminalIDs()
        harness.bridge.startOwn(Self.slot, onCreated: ids.callback())
        #expect(await ids.mailbox.next() == .some("own1"))
    }

    @Test func startOwnClosesTheObserverStreamAndIgnoresItsLateEvents() async throws {
        let (harness, old) = try await Self.observingTheirs()
        old.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/theirs"))))
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/theirs")
        harness.sink.reset()
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        #expect(await old.handle.closed.next() == true)
        #expect(await harness.states.next { $0.connection == .connecting && $0.terminalID == nil }?.metadata == nil)
        let open = try await harness.nextOpen()
        old.events(.frame(.replay(Data("late".utf8))))
        old.events(.frame(.replayEnd))
        old.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/late"))))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.snapshot.metadata == nil)
        #expect(open.terminalID == "own1")
    }

    @Test func startOwnReplayStartsWithAReset() async throws {
        let (harness, _) = try await Self.observingTheirs()
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        let open = try await harness.nextOpen()
        harness.sink.reset()
        open.events(.frame(.replay(Data("own".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("own".utf8))])
        #expect(harness.bridge.snapshot.connection == .live(.controller))
    }

    @Test func startOwnNeverEndsOrForgetsTheObservedTerminal() async throws {
        let (harness, _) = try await Self.observingTheirs()
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        let open = try await harness.nextOpen()
        open.events(.frame(.replayEnd))
        harness.bridge.close()
        let calls = harness.channel.calls.buffered
        #expect(!calls.contains { if case .terminate(_, let id) = $0 { id == "theirs" } else { false } })
        #expect(!calls.contains { if case .forget(_, let id) = $0 { id == "theirs" } else { false } })
    }

    @Test func startOwnCreateFailureReturnsToObservingWithTheError() async throws {
        let error = GatewayCallError.belfry(.http(status: 403, message: "creating terminals isn't permitted"))
        let (harness, _) = try await Self.observingTheirs(createError: error)
        let ids = LockedTerminalIDs()
        harness.bridge.startOwn(Self.slot, onCreated: ids.callback())
        #expect(await ids.mailbox.next() == .some(nil))
        let open = try await harness.nextOpen()
        #expect(open.terminalID == "theirs")
        #expect(open.role == .observer)
        harness.sink.reset()
        // Geometry first, as the surface already has it: the replay isn't held.
        open.events(.frame(.geometry(Self.grid)))
        open.events(.frame(.replay(Data("theirs".utf8))))
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("theirs".utf8))])
        let snapshot = harness.bridge.snapshot
        #expect(snapshot.connection == .live(.observer))
        #expect(snapshot.terminalID == "theirs")
        #expect(snapshot.slotResolution == .observing)
        #expect(snapshot.observedSlot == Self.observedTheirs)
        #expect(snapshot.startOwnError == error)
        #expect(!harness.states.buffered.contains { if case .stopped = $0.connection { true } else { false } })
        #expect(harness.bridge.persistedRecord?.terminalID == "theirs")
        #expect(harness.bridge.persistedRecord?.role == .observer)
        #expect(RemoteTabStatusText.statusLine(snapshot.connection, server: "gordon", observedSlot: snapshot.observedSlot, startOwnError: snapshot.startOwnError)
            == RemoteTerminalError(error, operation: .create, serverName: "gordon").message)
    }

    @Test func startOwnAfterAFailureClearsTheError() async throws {
        let error = GatewayCallError.belfry(.http(status: 400, message: "bad dir"))
        let (harness, _) = try await Self.observingTheirs(createError: error)
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        let back = try await harness.nextOpen()
        back.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.startOwnError == error)
        harness.channel.reply { call in
            switch call {
            case .create: .success(.created(Self.slotInfo("own1"), usage: nil))
            default: .success(.done)
            }
        }
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        let open = try await harness.nextOpen()
        #expect(open.terminalID == "own1")
        #expect(harness.bridge.snapshot.startOwnError == nil)
    }

    @Test func startOwnIsIgnoredWithoutAnObservedSlot() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine")], created: Self.slotInfo("own1"))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        let ids = LockedTerminalIDs()
        harness.bridge.startOwn(Self.slot, onCreated: ids.callback())
        #expect(await ids.mailbox.next() == .some(nil))
        #expect(!harness.channel.calls.buffered.contains { if case .create = $0 { true } else { false } })
        #expect(harness.bridge.snapshot.terminalID == "mine")
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func startOwnTerminalBecomesAControlClaim() async throws {
        let controls = RemoteControlRegistry()
        let (harness, _) = try await Self.observingTheirs(controls: controls)
        #expect(harness.bridge.controlClaim == nil)
        harness.bridge.startOwn(Self.slot, onCreated: { _ in })
        _ = try await harness.nextOpen()
        #expect(harness.bridge.controlClaim == Self.claim("own1"))
        let other = FakeControlHolder()
        controls.register(other)
        #expect(controls.deciding(pin: Self.server.pin, terminalID: "own1", for: other, { $0 }) == true)
    }
}

nonisolated struct ObservedSlotTests {
    static let labels = ["batty.project": "p1", "batty.slot": "0.1"]

    private func info(creator: TerminalCreator?, client: String? = nil, labels: [String: String] = Self.labels) -> TerminalInfo {
        TerminalInfo(id: "t", title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, creator: creator, client: client, labels: labels)
    }

    @Test func observedSlotOfOwnKeyOtherClientIsDevice() {
        #expect(ObservedSlot.of(info(creator: .device(name: "Mac", keyHash: "k"), client: "agora"), myKeyHash: "k", myClient: "batty")?.origin == .device(name: "Mac"))
        #expect(ObservedSlot.of(info(creator: .device(name: "Mac", keyHash: "k"), client: "batty"), myKeyHash: "k", myClient: "batty") == nil)
    }

    @Test func observedSlotNeedsBothSlotLabels() {
        #expect(ObservedSlot.of(info(creator: .device(name: "MBP", keyHash: "ff"), labels: ["batty.project": "p1"]), myKeyHash: "k", myClient: "batty") == nil)
        #expect(ObservedSlot.of(info(creator: .device(name: "MBP", keyHash: "ff"), labels: ["batty.slot": "0.1"]), myKeyHash: "k", myClient: "batty") == nil)
        #expect(ObservedSlot.of(info(creator: .device(name: "MBP", keyHash: "ff")), myKeyHash: "k", myClient: "batty") == ObservedSlot(origin: .device(name: "MBP"), projectID: "p1", slot: "0.1"))
    }

    @Test func observedSlotIsNilForThisMacsKey() {
        #expect(ObservedSlot.of(info(creator: .device(name: "Mac", keyHash: "k")), myKeyHash: "k", myClient: "batty") == nil)
        #expect(ObservedSlot.of(info(creator: .device(name: "Mac", keyHash: "ff")), myKeyHash: nil, myClient: "batty") == nil)
    }

    @Test func observedSlotMatchesByKeyHashNeverByName() {
        #expect(ObservedSlot.of(info(creator: .device(name: "This Mac", keyHash: "ff")), myKeyHash: "k", myClient: "batty")?.origin == .device(name: "This Mac"))
    }

    /// Whatever its labels say, it isn't in the slot.
    @Test func observedSlotIsNilUnlessADeviceMadeIt() {
        for creator in [TerminalCreator.local(client: "batty"), .local(client: "kolo"), .unknown(type: "relay"), nil] {
            #expect(ObservedSlot.of(info(creator: creator), myKeyHash: "k", myClient: "batty") == nil)
        }
    }

    @Test func slotLabelsParseIntoPaneAndTab() {
        #expect(ProjectSlotRequest.parseSlot("1.0").map { [$0.pane, $0.tab] } == [1, 0])
        #expect(ProjectSlotRequest.parseSlot("1") == nil)
        #expect(ProjectSlotRequest.parseSlot("a.b") == nil)
        #expect(ProjectSlotRequest.parseSlot("1.-1") == nil)
    }
}

// MARK: - Take Control and Observe Only (#0844)

nonisolated extension RemoteTerminalBridgeTests {
    static func owned(_ id: String = "t1", creatorKey: String? = ackKeyHash, client: String? = "batty", controller: String? = nil, controlledByKey: String? = nil) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            controller: controller, controlledBy: controlledByKey.map { .device(name: controller ?? "Mac", keyHash: $0) },
            creator: creatorKey.map { .device(name: "Mac", keyHash: $0) }, client: client)
    }

    /// A live observer Tab whose who-controls lookup has answered.
    static func liveObserver(listing list: [TerminalInfo] = [owned(controller: "belfry attach")], controls: RemoteControlRegistry? = nil) async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer), controls: controls)
        harness.channel.reply(Self.listing(list))
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        return (harness, open)
    }

    @Test func observerReplayRecordsTheCreatorAndController() async throws {
        let (harness, _) = try await Self.liveObserver()
        let control = try #require(harness.bridge.snapshot.control)
        #expect(control.controllerName == "belfry attach")
        #expect(control.creatorIsMine == true)
        #expect(!control.heldByThisMac)
        #expect(!control.creatorOnlyByOther)
    }

    @Test func anotherDevicesTerminalIsNotMine() async throws {
        let (harness, _) = try await Self.liveObserver(listing: [Self.owned(creatorKey: "other")])
        #expect(harness.bridge.snapshot.control?.creatorIsMine == false)
        #expect(harness.bridge.snapshot.control?.controllerName == nil)
    }

    @Test func takeControlReattachesAsControllerWithoutIfUncontrolled() async throws {
        let (harness, first) = try await Self.liveObserver()
        harness.bridge.takeControl()
        let second = try await harness.nextOpen()
        #expect(await first.handle.closed.next() == true)
        #expect(second.role == .controller)
        #expect(!second.ifUncontrolled)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(await second.handle.sent.next() == .resize(Self.grid))
        harness.bridge.handleWrite(Data("ls".utf8))
        #expect(await second.handle.sent.next() == .sequencedInput(seq: 1, Data("ls".utf8)))
    }

    @Test func takeControlSavesControllerAndClearsTheKeptRole() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info(controller: "MacBook Pro")]))
        let first = try await harness.start()
        #expect(first.role == .observer)
        first.events(.frame(.replayEnd))
        await harness.bridge.pendingControlLookup?.value
        harness.bridge.takeControl()
        let second = try await harness.nextOpen()
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.persistedRecord?.role == .controller)
        harness.bridge.observeOnly()
        _ = try await harness.nextOpen()
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func observeOnlyReattachesAsObserverAndSavesObserver() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.frame(.replayEnd))
        harness.bridge.observeOnly()
        let second = try await harness.nextOpen()
        #expect(await first.handle.closed.next() == true)
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.persistedRecord?.role == .observer)
    }

    @Test func takeControlDoesNothingUnlessLive() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        _ = try await harness.start()
        harness.bridge.takeControl()
        harness.bridge.observeOnly()
        #expect(harness.channel.opens.buffered.isEmpty)
        // A live controller doesn't take control again, an observer doesn't observe again.
        let (observer, _) = try await Self.liveObserver()
        observer.bridge.observeOnly()
        #expect(observer.channel.opens.buffered.isEmpty)
    }

    private func failedTakeControl(_ reason: GatewayStreamEnded.Reason) async throws -> (Harness, FakeRemoteChannel.Open) {
        let (harness, _) = try await Self.liveObserver()
        harness.bridge.takeControl()
        let taking = try await harness.nextOpen()
        taking.events(.ended(reason, terminal: nil))
        let observing = try await harness.nextOpen()
        #expect(observing.role == .observer)
        #expect(harness.bridge.persistedRecord?.role == .observer)
        return (harness, observing)
    }

    @Test func takeControlRefusedReturnsToObservingWithTheReason() async throws {
        let (harness, observing) = try await failedTakeControl(.refused("not permitted: control"))
        #expect(harness.bridge.snapshot.takeControlError == .refused("not permitted: control"))
        observing.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
        #expect(harness.bridge.snapshot.takeControlError == .refused("not permitted: control"))
        #expect(RemoteTabStatusText.statusLine(.live(.observer), server: "gordon", takeControlError: harness.bridge.snapshot.takeControlError) == "gordon refused control: not permitted: control")
    }

    @Test func takeControlNeedingRecentSignInReturnsToObserving() async throws {
        let error = GatewayCallError.belfry(.unauthorized(GatewayAuthChallenge(error: "insufficient_user_authentication", description: nil, maxAge: 300)))
        let (harness, _) = try await failedTakeControl(.failed(error))
        #expect(harness.bridge.snapshot.takeControlError == .unavailable(error))
        #expect(harness.clock.pendingCount == 0)
    }

    @Test func takeControlTransientFailureObservesAndNeverRetriesAsController() async throws {
        let error = GatewayCallError.transport(domain: "test", code: 54, message: "reset")
        let (harness, observing) = try await failedTakeControl(.failed(error))
        #expect(harness.bridge.snapshot.takeControlError == .unavailable(error))
        // A later drop retries as an observer.
        observing.events(.ended(.failed(error), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(try await harness.nextOpen().role == .observer)
    }

    @Test func takeControlGoneStopsAsGone() async throws {
        let (harness, _) = try await Self.liveObserver()
        harness.bridge.takeControl()
        let taking = try await harness.nextOpen()
        taking.events(.ended(.gone, terminal: nil))
        #expect(harness.bridge.snapshot.connection == .stopped(.gone))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func takeControlErrorClearsOnObserveOnly() async throws {
        let (harness, observing) = try await failedTakeControl(.refused("no"))
        observing.events(.frame(.replayEnd))
        harness.bridge.takeControl()
        let taking = try await harness.nextOpen()
        taking.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.takeControlError == nil)
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        harness.bridge.observeOnly()
        #expect(harness.bridge.snapshot.takeControlError == nil)
    }

    @Test func takeControlYieldsAnotherTabHereAtOnce() async throws {
        let controls = RemoteControlRegistry()
        let a = Harness(request: .attach(terminalID: "t1", role: .controller), controls: controls)
        let aOpen = try await a.start()
        aOpen.events(.frame(.replayEnd))
        #expect(await aOpen.handle.sent.next() == .resize(Self.grid))
        #expect(a.bridge.controlClaim != nil)
        let (b, _) = try await Self.liveObserver(controls: controls)
        b.bridge.takeControl()
        // Before any frame reaches A.
        #expect(a.bridge.snapshot.connection == .live(.observer))
        #expect(a.bridge.controlClaim == nil)
        #expect(a.bridge.snapshot.control?.heldByThisMac == true)
        #expect(a.bridge.persistedRecord?.role == .observer)
        a.bridge.handleWrite(Data("x".utf8))
        #expect(aOpen.handle.sent.buffered.isEmpty)
        #expect(a.channel.opens.buffered.isEmpty)
        #expect(try await b.nextOpen().role == .controller)
        // Belfry's demotion then reaches A, which already yielded: not reported.
        aOpen.events(.frame(.role(.observer)))
        await a.bridge.pendingControlLookup?.value
        #expect(a.bridge.snapshot.demotion == nil)
    }

    @Test func demotionLooksUpWhoTookControl() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply(Self.listing([Self.owned(controller: "MacBook Pro", controlledByKey: "other")]))
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        let snapshot = harness.bridge.snapshot
        #expect(snapshot.demotion == RemoteDemotion(sequence: 1, controllerName: "MacBook Pro"))
        #expect(snapshot.control?.controllerName == "MacBook Pro")
        #expect(snapshot.control?.heldByThisMac == false)
    }

    @Test func staleDemotionLookupIsNotReportedAfterTakeControl() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        let bridge = harness.bridge
        let firstLookup = NSLock()
        var invalidated = false
        let list = Self.listing([Self.owned(controller: "MacBook Pro", controlledByKey: "other")])
        harness.channel.reply { [weak bridge] call in
            if case .terminals = call, firstLookup.withLock({ defer { invalidated = true }; return !invalidated }) {
                bridge?.invalidateStreamForTesting()
            }
            return list(call)
        }
        open.events(.frame(.role(.observer)))
        await bridge.pendingControlLookup?.value
        #expect(bridge.snapshot.demotion == nil)

        bridge.takeControl()
        let controller = try await harness.nextOpen()
        controller.events(.frame(.replayEnd))
        bridge.observeOnly()
        let observer = try await harness.nextOpen()
        observer.events(.frame(.replayEnd))
        await bridge.pendingControlLookup?.value
        #expect(bridge.snapshot.connection == .live(.observer))
        #expect(bridge.snapshot.control?.controllerName == "MacBook Pro")
        #expect(bridge.snapshot.demotion == nil)
    }

    @Test func demotionLookupFailureStillReportsTheDemotion() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayEnd))
        harness.channel.reply { _ in .failure(.belfry(.http(status: 403, message: "not permitted"))) }
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.demotion == RemoteDemotion(sequence: 1, controllerName: nil))
        #expect(harness.bridge.snapshot.control == nil)
    }

    @Test func yieldedTabThatWasReconnectingComesBackAsObserver() async throws {
        let controls = RemoteControlRegistry()
        let a = Harness(request: .attach(terminalID: "t1", role: .controller), controls: controls)
        let aOpen = try await a.start()
        aOpen.events(.frame(.replayEnd))
        aOpen.events(.ended(.failed(.transport(domain: "test", code: 54, message: "reset")), terminal: nil))
        #expect(await a.clock.waitForSleepers(1))
        #expect(a.bridge.controlClaim != nil)
        let (b, _) = try await Self.liveObserver(controls: controls)
        b.bridge.takeControl()
        #expect(a.bridge.controlClaim == nil)
        #expect(await a.clock.advance(by: .seconds(1)) == 1)
        #expect(try await a.nextOpen().role == .observer)
    }
}

// MARK: - Replay starting mid-payload (#0940)

nonisolated extension RemoteTerminalBridgeTests {
    static let base64Tail = Data(repeating: UInt8(ascii: "Q"), count: 100 * 1024)
    static let afterPayload = Data("\u{1B}_Gm=0;QUJD\u{1B}\\prompt$ ".utf8)

    private func replayed(_ harness: Harness) -> Data? {
        for call in harness.sink.calls.reversed() {
            if case .replay(let data) = call { return data }
        }
        return nil
    }

    @Test func replayStartingInsideApcBeginsAfterItsTerminator() async throws {
        let harness = Harness()
        let open = try await harness.start()
        let payload = Self.base64Tail + Data([0x1B, 0x5C]) + Self.afterPayload
        let start: UInt64 = 4096
        let end = start + UInt64(payload.count)
        open.events(.frame(.replayPosition(ReplayPosition(start: start, end: end, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(payload.prefix(60 * 1024))))
        open.events(.frame(.replay(payload.dropFirst(60 * 1024))))
        open.events(.frame(.replayEnd))
        #expect(replayed(harness) == Self.afterPayload)
        harness.bridge.reattach(role: .controller)
        #expect(try await harness.nextOpen().since == end)
    }

    @Test func replayStartingInsideOscBeginsAfterItsTerminator() async throws {
        let harness = Harness()
        let open = try await harness.start()
        let payload = Data("ze=9;inline=1:QUJDREVGR0hJ\u{07}".utf8) + Self.afterPayload
        open.events(.frame(.replayPosition(ReplayPosition(start: 20, end: 20 + UInt64(payload.count), truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(payload)))
        open.events(.frame(.replayEnd))
        #expect(replayed(harness) == Self.afterPayload)
    }

    /// The fixture has a terminator early and starts with neither a newline
    /// nor a terminator, so a guard that ran by mistake would visibly cut.
    static let uncut = Data("x=1\u{1B}\\ more\nprompt$ ".utf8)

    @Test func replayFromOffsetZeroPassesThroughUnchanged() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: UInt64(Self.uncut.count), truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Self.uncut)))
        open.events(.frame(.replayEnd))
        #expect(replayed(harness) == Self.uncut)
    }

    @Test func replayWithoutPositionPassesThroughUnchanged() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replay(Self.uncut)))
        open.events(.frame(.replayEnd))
        #expect(replayed(harness) == Self.uncut)
    }

    @Test func reattachReplayAfterAGapFollowsTheOldScreen() async throws {
        let harness = Harness()
        let first = try await liveWithPositionAtZero(harness)
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        harness.sink.reset()
        let payload = Data("QUJDREVG\u{1B}\\".utf8) + Self.afterPayload
        second.events(.frame(.replayPosition(ReplayPosition(start: 8, end: 8 + UInt64(payload.count), truncated: true, droppedBytes: 8))))
        second.events(.frame(.replay(payload)))
        second.events(.frame(.replayEnd))
        // The buffer wrapped past the saved offset 0: all of it is unseen.
        let gap = RemoteTerminalBridge.gapPrefix
        #expect(harness.sink.calls == [.unseenReplay(gap + Self.afterPayload, from: gap.count)])
        _ = first
    }

    private func liveWithPositionAtZero(_ harness: Harness) async throws -> FakeRemoteChannel.Open {
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        return open
    }
}

// MARK: - The folder before any metadata frame (#0941)

nonisolated extension RemoteTerminalBridgeTests {
    static func createdHarness(requesting folder: String?, replyFolder: String?) -> Harness {
        let harness = Harness(request: .create(workingDirectory: folder, command: nil, labels: [:]))
        let created = TerminalInfo(id: "new1", title: "zsh", workingDirectory: replyFolder, createdAt: Date(timeIntervalSince1970: 0), columns: 100, rows: 30)
        harness.channel.reply { call in
            if case .create = call { return .success(.created(created, usage: nil)) }
            return .success(.done)
        }
        return harness
    }

    @Test func createReplySeedsWorkingDirectory() async throws {
        let harness = Self.createdHarness(requesting: nil, replyFolder: "/home/pi")
        let open = try await harness.start()
        #expect(open.terminalID == "new1")
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/home/pi")
        #expect(harness.bridge.snapshot.home == "/home/pi")
    }

    @Test func createReplyWithAbsoluteRequestLeavesHomeUnknown() async throws {
        let harness = Self.createdHarness(requesting: "/srv", replyFolder: "/srv")
        _ = try await harness.start()
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/srv")
        #expect(harness.bridge.snapshot.home == nil)
    }

    @Test func restoreProbeSeedsWorkingDirectoryFromTheList() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        let info = TerminalInfo(
            id: "t1", title: "zsh", workingDirectory: "/home/pi/src", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
            creator: .device(name: "This Mac", keyHash: Self.ackKeyHash), client: "batty")
        harness.channel.reply(Self.listing([info]))
        let open = try await harness.start()
        #expect(open.terminalID == "t1")
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/home/pi/src")
        #expect(harness.bridge.snapshot.home == nil)
    }

    @Test func liveMetadataFrameWinsOverObserverLookup() async throws {
        var listed = Self.owned(controller: "belfry attach")
        listed.workingDirectory = "/old"
        let (harness, open) = try await Self.liveObserver(listing: [listed])
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/old", "nothing known yet, so the lookup seeds it")
        open.events(.frame(.metadata(TerminalMetadata(workingDirectory: "/new"))))
        open.events(.frame(.role(.observer)))
        await harness.bridge.pendingControlLookup?.value
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/new")
    }

    @Test func projectSlotFoundTerminalSeedsItsFolder() async throws {
        let mine = TerminalInfo(
            id: "mine", title: "zsh", workingDirectory: "/home/pi/proj", createdAt: Date(timeIntervalSince1970: 5), columns: 80, rows: 24,
            creator: .device(name: "Mac", keyHash: Self.myKey), labels: Self.slot.labels)
        let harness = Self.slotHarness([mine])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(harness.bridge.snapshot.metadata?.workingDirectory == "/home/pi/proj")
    }
}

// MARK: - Ownership (#0943)

nonisolated extension RemoteTerminalBridgeTests {
    static let foreign = TerminalCreator.device(name: "MacBook Pro", keyHash: "ffee")

    @Test func projectSlotDoesNotPickOwnKeyOtherClientAsMine() async throws {
        let harness = Self.slotHarness([Self.slotInfo("agora", client: "agora")])
        let open = try await harness.start()
        #expect(open.terminalID == "agora")
        #expect(open.role == .observer)
        #expect(harness.bridge.snapshot.slotResolution == .observing)
        #expect(harness.bridge.snapshot.observedSlot?.origin == .device(name: "Mac"))
    }

    @Test func projectSlotPicksOwnKeyNilClientAsMine() async throws {
        let harness = Self.slotHarness([Self.slotInfo("mine", client: nil)])
        let open = try await harness.start()
        #expect(open.terminalID == "mine")
        #expect(open.role == .controller)
        #expect(harness.bridge.snapshot.slotResolution == .reconnected)
        #expect(harness.bridge.snapshot.observedSlot == nil)
    }

    private func restoreStopped(_ info: TerminalInfo, savedRole: TerminalRole, expected: RemoteStopReason) async -> Harness {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: savedRole))
        harness.channel.reply(Self.listing([info]))
        harness.bridge.start()
        harness.bridge.handleResize(Self.grid)
        _ = await harness.state { $0 == .stopped(expected) }
        return harness
    }

    @Test(arguments: [TerminalRole.controller, .observer])
    func restoreOfNonOwnTerminalStopsWithStartedFrom(savedRole: TerminalRole) async throws {
        let harness = await restoreStopped(Self.info(creator: Self.foreign, client: "batty"), savedRole: savedRole, expected: .notOwn(.device(name: "MacBook Pro")))
        #expect(harness.bridge.snapshot.connection == .stopped(.notOwn(.device(name: "MacBook Pro"))))
        #expect(harness.channel.opens.buffered.isEmpty)
        #expect(harness.clock.pendingCount == 0)
        harness.bridge.setOnScreen(true)
        #expect(harness.bridge.persistedRecord == nil)
        #expect(!RemoteTabControl.canRetry(harness.bridge.snapshot.connection))
        harness.bridge.retryNow()
        #expect(harness.bridge.snapshot.connection == .stopped(.notOwn(.device(name: "MacBook Pro"))))
    }

    @Test func restoreOfOwnKeyOtherClientStops() async throws {
        let harness = await restoreStopped(
            Self.info(creator: .device(name: "This Mac", keyHash: Self.ackKeyHash), client: "agora"), savedRole: .controller,
            expected: .notOwn(.device(name: "This Mac")))
        #expect(harness.bridge.snapshot.connection == .stopped(.notOwn(.device(name: "This Mac"))))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    /// Also under this app's name, and never as controller.
    @Test(arguments: ["kolo", "batty"], [TerminalRole.observer, .controller])
    func restoreOfServerTerminalStopsNamingTheServer(client: String, savedRole: TerminalRole) async throws {
        let harness = await restoreStopped(Self.info(creator: .local(client: client), client: client), savedRole: savedRole, expected: .notOwn(.server))
        #expect(harness.bridge.snapshot.connection == .stopped(.notOwn(.server)))
        #expect(harness.channel.opens.buffered.isEmpty)
    }

    @Test func restoreOfNonOwnExitedTerminalNeverForgets() async throws {
        let harness = await restoreStopped(
            Self.info(state: .exited(code: 3), creator: Self.foreign, client: "batty"), savedRole: .controller, expected: .notOwn(.device(name: "MacBook Pro")))
        #expect(harness.bridge.snapshot.connection == .stopped(.notOwn(.device(name: "MacBook Pro"))))
        #expect(Self.isList(await harness.channel.calls.next()))
        harness.bridge.close()
        await harness.bridge.closeForget?.value
        #expect(harness.bridge.closeForget == nil)
        #expect(harness.channel.calls.buffered.isEmpty)
    }

    @Test func restoreOfOwnNilClientTerminalReattachesAsController() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.reply(Self.listing([Self.info(client: nil)]))
        let open = try await harness.start()
        #expect(open.role == .controller)
        open.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.controller))
        #expect(harness.bridge.persistedRecord?.role == .controller)
    }

    @Test func controllerReconnectOfNonOwnTerminalObserves() async throws {
        let harness = Harness()
        harness.channel.reply(Self.listing([Self.info(creator: Self.foreign, client: "batty")]))
        let first = try await harness.start()
        #expect(first.role == .controller)
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
    }

    @Test func observerReconnectOfNonOwnTerminalKeepsObserving() async throws {
        let harness = Harness(request: .attach(terminalID: "t1", role: .observer))
        harness.channel.reply(Self.listing([Self.info(creator: Self.foreign, client: "batty")]))
        let first = try await harness.start()
        #expect(first.role == .observer)
        first.events(.frame(.replayEnd))
        first.events(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        let second = try await harness.nextOpen()
        #expect(second.role == .observer)
        second.events(.frame(.replayEnd))
        #expect(harness.bridge.snapshot.connection == .live(.observer))
    }

    @Test func restoreWithoutAReadyKeyKeepsTodaysRule() async throws {
        let harness = Harness(request: .restore(terminalID: "t1", savedRole: .controller))
        harness.channel.setStatus(.connected(GatewayHelloAck(
            protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: .failed(reason: "no key"))))
        harness.channel.reply(Self.listing([Self.info(creator: Self.foreign, client: "agora")]))
        let open = try await harness.start()
        #expect(open.role == .controller)
    }

    // MARK: - The clipboard

    static let copy = Data("\u{1B}]52;c;b2xk\u{07}".utf8)
    /// A copy ended by BEL and one by ST, kitty's, iTerm2's, and a read, with text around them.
    static let oldCopies = Data("a".utf8) + copy + Data("b\u{1B}]52;c;b2xk\u{1B}\\c\u{1B}]5522;type=read;Lg==\u{1B}\\d\u{1B}]52;c;?\u{07}\u{1B}]1337;Copy=:b2xk\u{07}e".utf8)

    static func position(_ start: Int, _ end: Int) -> StreamFrame {
        .replayPosition(ReplayPosition(start: UInt64(start), end: UInt64(end), truncated: false, droppedBytes: 0))
    }

    /// In chunks that end inside the sequences.
    @Test(arguments: [1, 5, 1000])
    func aFirstReplayRunsNoOldCopy(chunk: Int) async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(Self.position(0, Self.oldCopies.count)))
        for start in stride(from: 0, to: Self.oldCopies.count, by: chunk) {
            open.events(.frame(.replay(Data(Self.oldCopies.dropFirst(start).prefix(chunk)))))
        }
        open.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("abcde".utf8))])
    }

    @Test func aReplayWithoutPositionRunsNoOldCopy() async throws {
        let harness = Harness()
        let first = try await harness.start()
        first.events(.frame(.replay(Self.oldCopies)))
        first.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(Data("abcde".utf8))])
        harness.bridge.reattach(role: .controller)
        let second = try await harness.nextOpen()
        harness.sink.reset()
        second.events(.frame(.replay(Self.oldCopies)))
        second.events(.frame(.replayEnd))
        #expect(harness.sink.calls == [.discard, .replay(RemoteTerminalBridge.reset + Data("abcde".utf8))])
    }

    @Test func aCopyAfterTheReplayIsPassedOn() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(Self.position(0, Self.copy.count + 1)))
        open.events(.frame(.replay(Self.copy + Data("$".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Self.copy)))
        #expect(harness.sink.calls == [.discard, .replay(Data("$".utf8)), .receive(Self.copy)])
    }
}
