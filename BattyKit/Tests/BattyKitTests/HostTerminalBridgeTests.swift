// HostTerminalBridgeTests.swift

@testable import BattyKit
import Foundation
import HostProtocol
import Testing

nonisolated final class FakeTransport: TerminalTransport, @unchecked Sendable {
    enum Call: Equatable {
        case start(UUID, SpawnSpec)
        case attach(UUID)
        case input(Data)
        case resize(UInt16, UInt16)
        case close
        case detach
        case forget
    }

    let keepsRunningAfterQuit: Bool
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var events: (@Sendable (TransportEvent) -> Void)?

    let keepsAllInput: Bool
    /// Set by a test before the bridge uses the transport.
    var shellPID: pid_t?
    /// Runs inside `start`, before it returns.
    var duringStart: (@Sendable () -> Void)?
    var duringAttach: (@Sendable () -> Void)?
    /// Runs before an attach takes over the events.
    var beforeAttach: (@Sendable () -> Void)?
    var duringForget: (@Sendable () -> Void)?

    init(keepsRunningAfterQuit: Bool = false, keepsAllInput: Bool = true) {
        self.keepsRunningAfterQuit = keepsRunningAfterQuit
        self.keepsAllInput = keepsAllInput
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    func emit(_ event: TransportEvent) {
        let events = lock.withLock { self.events }
        events?(event)
    }

    func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void) {
        lock.withLock {
            self.events = events
            recorded.append(.start(sessionID, spec))
        }
        duringStart?()
    }

    func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void) {
        beforeAttach?()
        lock.withLock {
            self.events = events
            recorded.append(.attach(sessionID))
        }
        duringAttach?()
    }

    func sendInput(_ data: Data) {
        lock.withLock { recorded.append(.input(data)) }
    }

    func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        lock.withLock { recorded.append(.resize(cols, rows)) }
    }

    func close() {
        lock.withLock { recorded.append(.close) }
    }

    func detach() {
        lock.withLock { recorded.append(.detach) }
    }

    func forget() {
        lock.withLock { recorded.append(.forget) }
        duringForget?()
    }
}

nonisolated final class FakeSurfaceSink: HostSurfaceSink, @unchecked Sendable {
    enum Call: Equatable {
        case receive(Data)
        case replay(Data)
        case discard
        case finish(UInt32, UInt64)
        case wait
    }

    private let lock = NSLock()
    private var recorded: [Call] = []

    var calls: [Call] {
        lock.withLock { recorded }
    }

    var onReceive: (@Sendable () -> Void)?

    func receive(_ data: Data) {
        lock.withLock { recorded.append(.receive(data)) }
        onReceive?()
    }

    func receiveReplay(_ data: Data) {
        lock.withLock { recorded.append(.replay(data)) }
    }

    func discardPendingOutput() -> Int {
        lock.withLock { recorded.append(.discard) }
        return 0
    }

    func finish(exitCode: UInt32, runtimeMilliseconds: UInt64) {
        lock.withLock { recorded.append(.finish(exitCode, runtimeMilliseconds)) }
    }

    var pendingOutputParsed = true
    var onWait: (@Sendable () -> Void)?

    func waitForPendingOutput() -> Bool {
        lock.withLock { recorded.append(.wait) }
        onWait?()
        return pendingOutputParsed
    }
}

/// Returns once every wait for a restored screen begun so far is over.
nonisolated func restoredScreensParsed() async {
    await withCheckedContinuation { done in
        HostTerminalBridge.screenParseQueue.async { done.resume() }
    }
}

nonisolated struct HostTerminalBridgeTests {
    private let tabID = UUID()

    private func inputs(paneID: UUID? = nil) -> HostSpawnInputs {
        HostSpawnInputs(tabID: tabID, paneID: paneID, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: ["PATH": "/bin"], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")
    }

    private func makeBridge(mode: HostTerminalBridge.Mode = .start) -> (HostTerminalBridge, FakeTransport, FakeSurfaceSink) {
        let transport = FakeTransport()
        let sink = FakeSurfaceSink()
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: transport, mode: mode)
        bridge.setSink(sink)
        return (bridge, transport, sink)
    }

    @Test func firstResizeStartsWithBuiltSpec() {
        let (bridge, transport, _) = makeBridge()
        let paneID = UUID()
        bridge.updateInputs { $0.paneID = paneID }
        bridge.handleResize(cols: 120, rows: 40, xpixel: 0, ypixel: 0)
        var expected = inputs(paneID: paneID)
        expected.paneID = paneID
        #expect(transport.calls == [.start(tabID, HostSpawnSpecBuilder.build(expected, cols: 120, rows: 40))])
        #expect(bridge.isStarted)
    }

    @Test func laterResizesSendResizeOnly() {
        let (bridge, transport, _) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleResize(cols: 100, rows: 30, xpixel: 0, ypixel: 0)
        #expect(transport.calls.count == 2)
        #expect(transport.calls.last == .resize(100, 30))
    }

    @Test func inputBeforeStartIsBufferedThenFlushed() {
        let (bridge, transport, _) = makeBridge()
        bridge.handleWrite(Data("ab".utf8))
        bridge.handleWrite(Data("c".utf8))
        #expect(transport.calls.isEmpty)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(transport.calls.last == .input(Data("abc".utf8)))
        bridge.handleWrite(Data("d".utf8))
        #expect(transport.calls.last == .input(Data("d".utf8)))
    }

    private func inputs(of transport: FakeTransport) -> Data {
        transport.calls.reduce(into: Data()) { if case .input(let data) = $1 { $0.append(data) } }
    }

    @Test func aLargePasteBeforeStartArrivesWhole() {
        let (bridge, transport, _) = makeBridge()
        let paste = PasteFixture.bracketed(PasteFixture.text(bytes: 3 * 1024 * 1024))
        PasteFixture.chunks(paste, size: 1_000_000).forEach(bridge.handleWrite)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(inputs(of: transport) == paste)
    }

    @Test func aWriteDuringStartStaysBehindHeldInput() {
        let (bridge, transport, _) = makeBridge()
        transport.duringStart = { [weak bridge] in bridge?.handleWrite(Data("second".utf8)) }
        bridge.handleWrite(Data("first,".utf8))
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleWrite(Data(",third".utf8))
        #expect(inputs(of: transport) == Data("first,second,third".utf8))
    }

    @Test func reattachBridgeAttachesInsteadOfStarting() {
        let (bridge, transport, _) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(transport.calls == [.attach(tabID), .resize(80, 24)])
    }

    @Test func snapshotChunksReplayOnceWhenTheAttachCompletes() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("ab".utf8)))
        transport.emit(.snapshot(Data("cd".utf8)))
        #expect(sink.calls.isEmpty)
        transport.emit(.attached)
        #expect(sink.calls == [.replay(Data("abcd".utf8))])
    }

    @Test func inputDuringASnapshotReachesTheShell() {
        let (bridge, transport, _) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("screen".utf8)))
        bridge.handleWrite(Data("x".utf8))
        #expect(transport.calls.last == .input(Data("x".utf8)))
        transport.emit(.attached)
        bridge.handleWrite(Data("y".utf8))
        #expect(transport.calls.last == .input(Data("y".utf8)))
    }

    /// #1175: the Tab has a screen already, and the snapshot holds it and
    /// what came since, so nothing may show twice.
    @Test func aReattachReplacesTheScreenOnce() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("old".utf8)))
        transport.emit(.attached)
        transport.emit(.reattaching)
        #expect(sink.calls == [.replay(Data("old".utf8))])
        transport.emit(.snapshot(Data("old,".utf8)))
        transport.emit(.snapshot(Data("missed".utf8)))
        transport.emit(.attached)
        transport.emit(.output(Data("live".utf8)))
        #expect(sink.calls == [.replay(Data("old".utf8)), .discard, .replay(Data("\u{1B}cold,missed".utf8)), .receive(Data("live".utf8))])
    }

    @Test func aReattachSendsTheSizeAgain() {
        let (bridge, transport, _) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleResize(cols: 100, rows: 30, xpixel: 0, ypixel: 0)
        transport.emit(.attached)
        let before = transport.calls.count
        transport.emit(.reattaching)
        #expect(transport.calls.count == before)
        transport.emit(.attached)
        #expect(Array(transport.calls.dropFirst(before)) == [.resize(100, 30)])
    }

    @Test func aHalfReceivedSnapshotIsDropped() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("half".utf8)))
        transport.emit(.reattaching)
        transport.emit(.snapshot(Data("whole".utf8)))
        transport.emit(.attached)
        #expect(sink.calls == [.discard, .replay(Data("\u{1B}cwhole".utf8))])
    }

    /// A create that never arrived starts its shell only now: there is no
    /// snapshot, and a later one isn't a replacement.
    @Test func aShellStartedAfterTheLossShowsItsOutputAsIs() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.reattaching)
        transport.emit(.output(Data("prompt".utf8)))
        #expect(sink.calls == [.receive(Data("prompt".utf8))])
    }

    @Test func lostInputDoesNotEndTheTab() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.attached)
        transport.emit(.inputLost)
        #expect(sink.calls.isEmpty)
        bridge.handleWrite(Data("x".utf8))
        #expect(transport.calls.last == .input(Data("x".utf8)))
    }

    @Test func attachedWithoutASnapshotReplaysNothing() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.attached)
        #expect(sink.calls.isEmpty)
    }

    @Test func outputAfterAnUnfinishedSnapshotReplaysItFirst() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("s".utf8)))
        transport.emit(.output(Data("o".utf8)))
        #expect(sink.calls == [.replay(Data("s".utf8)), .receive(Data("o".utf8))])
        transport.emit(.attached)
        #expect(sink.calls.count == 2)
    }

    @Test func failedAttachDropsAPartialSnapshot() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data("s".utf8)))
        transport.emit(.failed("m"))
        #expect(sink.calls == [.receive(HostTerminalBridge.dimmedLine("m")), .finish(127, 0)])
    }

    @Test func closeSendsCloseOnceAndStopsEverything() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.close()
        bridge.close()
        bridge.handleWrite(Data("x".utf8))
        bridge.handleResize(cols: 90, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.output(Data("late".utf8)))
        #expect(transport.calls.filter { $0 == .close }.count == 1)
        #expect(transport.calls.last == .close)
        #expect(sink.calls.isEmpty)
    }

    @Test func detachLeavesTheSessionRunning() {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: transport)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.detach()
        #expect(transport.calls.last == .detach)
        #expect(!transport.calls.contains(.close))
    }

    @Test func nothingIsSentAfterADetach() {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        do {
            let (bridge, _) = HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs(), transport: transport, mode: .restore)
            bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            bridge.detach()
            bridge.resolveRestore(.attach)
            bridge.handleResize(cols: 90, rows: 24, xpixel: 0, ypixel: 0)
            bridge.handleWrite(Data("x".utf8))
            bridge.close()
        }
        #expect(transport.calls == [.detach])
    }

    /// Nothing else could end or show it again, so it doesn't wait for the
    /// bridge to go away.
    @Test func aDetachedInProcessTerminalEndsWithItsBridge() {
        let transport = FakeTransport(keepsRunningAfterQuit: false)
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: transport)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.detach()
        #expect(transport.calls.last == .close)
        #expect(!transport.calls.contains(.detach))
    }

    /// The Tab closes while a new shell is on its way to the helper.
    @Test func aStartThatRacesACloseIsClosedAgain() throws {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        let sink = FakeSurfaceSink()
        do {
            let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: transport, mode: .restore)
            bridge.setSink(sink)
            transport.duringForget = { [weak bridge] in bridge?.close() }
            bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            bridge.resolveRestore(.exited(status: 0))
            transport.emit(.exited(status: 0, runtimeMilliseconds: 1))
        }
        let start = try #require(transport.calls.lastIndex { if case .start = $0 { true } else { false } })
        let firstClose = try #require(transport.calls.firstIndex(of: .close))
        #expect(firstClose < start)
        #expect(transport.calls.last == .close)
    }

    @Test func exitedEventFinishesSession() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.exited(status: 3, runtimeMilliseconds: 1234))
        #expect(sink.calls == [.finish(3, 1234)])
    }

    @Test func failedEventShowsMessageThenFinishes() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.failed("nope"))
        #expect(sink.calls.count == 2)
        #expect(sink.calls.last == .finish(127, 0))
    }

    @Test func outputEventReachesSinkInOrder() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.output(Data("one".utf8)))
        transport.emit(.output(Data("two".utf8)))
        #expect(sink.calls == [.receive(Data("one".utf8)), .receive(Data("two".utf8))])
    }

    @Test func backpressureWaitsForTheParserEveryChunk() {
        let (bridge, transport, sink) = makeBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        let chunk = Data(repeating: 0x61, count: HostTerminalBridge.backpressureChunk / 2)
        transport.emit(.output(chunk))
        #expect(!sink.calls.contains(.wait))
        transport.emit(.output(chunk))
        #expect(sink.calls.last == .wait)
        transport.emit(.output(chunk))
        #expect(sink.calls.filter { $0 == .wait }.count == 1)
    }

    @Test func replayedBytesDoNotTriggerBackpressure() {
        let (bridge, transport, sink) = makeBridge(mode: .reattach)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.snapshot(Data(repeating: 0x61, count: HostTerminalBridge.backpressureChunk)))
        transport.emit(.attached)
        transport.emit(.output(Data(repeating: 0x62, count: HostTerminalBridge.backpressureChunk / 2)))
        #expect(!sink.calls.contains(.wait))
    }

    // MARK: - Restore (#0696 Phase 2)

    @Test func restoreWaitsForTheOutcomeThenAttaches() {
        let (bridge, transport, _) = makeBridge(mode: .restore)
        bridge.handleWrite(Data("ls".utf8))
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleResize(cols: 100, rows: 30, xpixel: 0, ypixel: 0)
        #expect(transport.calls.isEmpty)
        bridge.resolveRestore(.attach)
        #expect(transport.calls == [.attach(tabID), .resize(100, 30), .input(Data("ls".utf8))])
        bridge.resolveRestore(.fresh)
        #expect(transport.calls.count == 3)
    }

    @Test func restoreOutcomeBeforeTheFirstResizeWaitsForIt() {
        let (bridge, transport, _) = makeBridge(mode: .restore)
        bridge.resolveRestore(.fresh)
        #expect(transport.calls.isEmpty)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(transport.calls == [.start(tabID, HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24))])
    }

    /// U4: replay, one line saying so, `forget`, then a new shell in the Tab.
    @Test func exitedWhileAwayReplaysForgetsAndStartsFresh() {
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.exited(status: 2))
        #expect(transport.calls == [.attach(tabID), .resize(80, 24)])
        transport.emit(.snapshot(Data("last words".utf8)))
        transport.emit(.attached)
        transport.emit(.exited(status: 2, runtimeMilliseconds: 10))
        #expect(transport.calls.suffix(2) == [.forget, .start(tabID, HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24))])
        #expect(sink.calls.first == .replay(Data("last words".utf8)))
        #expect(sink.calls.contains(.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.exitedWhileAwayMessage(status: 2)))))
        #expect(!sink.calls.contains { if case .finish = $0 { true } else { false } })
        transport.emit(.exited(status: 0, runtimeMilliseconds: 5))
        #expect(sink.calls.last == .finish(0, 5))
    }

    @Test func inputDuringAnExitedReplayGoesToTheNewShell() {
        let (bridge, transport, _) = makeBridge(mode: .restore)
        bridge.handleWrite(Data("a".utf8))
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.exited(status: 2))
        bridge.handleWrite(Data("b".utf8))
        transport.emit(.snapshot(Data("last words".utf8)))
        transport.emit(.attached)
        bridge.handleWrite(Data("c".utf8))
        #expect(inputs(of: transport).isEmpty)
        transport.emit(.exited(status: 2, runtimeMilliseconds: 10))
        #expect(transport.calls.last == .input(Data("abc".utf8)))
        bridge.handleWrite(Data("d".utf8))
        #expect(transport.calls.last == .input(Data("d".utf8)))
    }

    /// The exit arrives while `attach` still runs, and the bridge is held
    /// between showing it and starting the new shell while `attach` returns.
    @Test func anExitDuringTheAttachKeepsHeldInputForTheNewShell() {
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        let shown = DispatchSemaphore(value: 0)
        let attachReturned = DispatchSemaphore(value: 0)
        let restarted = DispatchSemaphore(value: 0)
        let bound = DispatchTimeInterval.seconds(Int(TestBounds.hangGuard))
        sink.onReceive = {
            shown.signal()
            _ = attachReturned.wait(timeout: .now() + bound)
        }
        transport.duringAttach = { [weak transport] in
            guard let transport else { return }
            DispatchQueue(label: "anExitDuringTheAttach").async {
                transport.emit(.exited(status: 2, runtimeMilliseconds: 10))
                restarted.signal()
            }
            _ = shown.wait(timeout: .now() + bound)
        }
        bridge.handleWrite(Data("held".utf8))
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.exited(status: 2))
        #expect(inputs(of: transport).isEmpty, "the old shell is gone")
        attachReturned.signal()
        #expect(restarted.wait(timeout: .now() + bound) == .success)
        #expect(transport.calls.suffix(3) == [.forget, .start(tabID, HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24)), .input(Data("held".utf8))])
    }

    @Test func aRefusedPasteDoesNotEndTheTab() {
        let (bridge, transport, sink) = makeBridge()
        let recorder = RefusalRecorder(tabID: tabID)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        transport.emit(.inputRefused)
        #expect(recorder.refusals.map(\.reason) == [.notReading])
        #expect(sink.calls.isEmpty)
        bridge.handleWrite(Data("x".utf8))
        #expect(transport.calls.last == .input(Data("x".utf8)))
    }

    // MARK: - The text of a restored Tab

    /// Holds the parser: meanwhile the transport's events still get through.
    @Test func aRestoredScreenIsAwaitedUntilItIsParsed() async {
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        let parsed = DispatchSemaphore(value: 0)
        sink.onWait = { _ = parsed.wait(timeout: .now() + TestBounds.hangGuard) }
        #expect(bridge.awaitsRestoredScreen)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        transport.emit(.snapshot(Data("old".utf8)))
        #expect(bridge.awaitsRestoredScreen)
        transport.emit(.attached)
        transport.emit(.output(Data("new".utf8)))
        #expect(sink.calls.filter { $0 != .wait } == [.replay(Data("old".utf8)), .receive(Data("new".utf8))])
        #expect(bridge.awaitsRestoredScreen)
        parsed.signal()
        await restoredScreensParsed()
        #expect(sink.calls.contains(.wait))
        #expect(!bridge.awaitsRestoredScreen)
    }

    /// The connection drops while the first replay is parsed: the second one
    /// replaces it, so the first one's end says nothing.
    @Test func aReplayThatIsReplacedIsAwaitedAgain() async {
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        let parsed = DispatchSemaphore(value: 0)
        sink.onWait = { _ = parsed.wait(timeout: .now() + TestBounds.hangGuard) }
        transport.emit(.attached)
        transport.emit(.reattaching)
        parsed.signal()
        await restoredScreensParsed()
        #expect(bridge.awaitsRestoredScreen)
        parsed.signal()
        transport.emit(.attached)
        await restoredScreensParsed()
        #expect(!bridge.awaitsRestoredScreen)
    }

    @Test func aFreshStartAwaitsNothing() {
        #expect(!makeBridge(mode: .start).0.awaitsRestoredScreen)
        #expect(!makeBridge(mode: .reattach).0.awaitsRestoredScreen)
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(bridge.awaitsRestoredScreen)
        bridge.resolveRestore(.fresh)
        #expect(!bridge.awaitsRestoredScreen)
        transport.emit(.attached)
        #expect(sink.calls.isEmpty)
    }

    @Test func theFallbackAwaitsNothing() {
        let (bridge, helper, local, sink) = makeFallbackBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        #expect(bridge.awaitsRestoredScreen)
        helper.emit(.unavailable("no helper"))
        #expect(bridge.isOnFallback)
        #expect(!bridge.awaitsRestoredScreen)
        local.emit(.attached)
        #expect(!sink.calls.contains(.wait))
    }

    /// What the Tab shows then is all there is.
    @Test(arguments: [TransportEvent.output(Data("x".utf8)), .exited(status: 1, runtimeMilliseconds: 1), .failed("lost"), .unavailable("no helper")])
    func anythingElseThatComesEndsTheWait(event: TransportEvent) {
        let (bridge, transport, _) = makeBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        #expect(bridge.awaitsRestoredScreen)
        transport.emit(event)
        #expect(!bridge.awaitsRestoredScreen)
    }

    @Test func aReconnectDoesNotAwaitAgain() async {
        let (bridge, transport, sink) = makeBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        transport.emit(.attached)
        await restoredScreensParsed()
        #expect(sink.calls == [.wait])
        transport.emit(.reattaching)
        #expect(!bridge.awaitsRestoredScreen)
        transport.emit(.snapshot(Data("s".utf8)))
        transport.emit(.attached)
        await restoredScreensParsed()
        #expect(sink.calls.filter { $0 == .wait }.count == 1)
    }

    // MARK: - Helper unreachable

    private func makeFallbackBridge(mode: HostTerminalBridge.Mode = .start) -> (HostTerminalBridge, FakeTransport, FakeTransport, FakeSurfaceSink) {
        let helper = FakeTransport()
        let local = FakeTransport()
        let sink = FakeSurfaceSink()
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: helper, mode: mode, fallback: { local })
        bridge.setSink(sink)
        return (bridge, helper, local, sink)
    }

    @Test func unreachableHelperFallsBackToAnInProcessShell() {
        let (bridge, helper, local, sink) = makeFallbackBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        helper.emit(.unavailable("no helper"))
        #expect(bridge.isOnFallback)
        #expect(helper.calls.last == .detach)
        #expect(local.calls == [.start(tabID, HostSpawnSpecBuilder.build(inputs(), cols: 80, rows: 24))])
        #expect(sink.calls == [.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.fallbackMessage))])
        helper.emit(.failed("Lost the terminal helper."))
        #expect(sink.calls.count == 1)
        bridge.handleWrite(Data("x".utf8))
        #expect(local.calls.last == .input(Data("x".utf8)))
        #expect(!helper.calls.contains(.input(Data("x".utf8))))
    }

    @Test func fallbackDropsAPartialSnapshot() {
        let (bridge, helper, local, sink) = makeFallbackBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        helper.emit(.snapshot(Data("s".utf8)))
        helper.emit(.unavailable("no helper"))
        #expect(bridge.isOnFallback)
        local.emit(.attached)
        local.emit(.output(Data("o".utf8)))
        #expect(!sink.calls.contains(.replay(Data("s".utf8))))
        #expect(sink.calls.last == .receive(Data("o".utf8)))
    }

    @Test func keepsRunningAfterQuitFollowsTheActiveTransport() {
        let helper = FakeTransport(keepsRunningAfterQuit: true)
        let local = FakeTransport()
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs(), transport: helper, mode: .start, fallback: { local })
        bridge.setSink(FakeSurfaceSink())
        #expect(bridge.keepsRunningAfterQuit)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        helper.emit(.unavailable("no helper"))
        #expect(bridge.isOnFallback)
        #expect(!bridge.keepsRunningAfterQuit)
    }

    @Test func realTransportsDeclareWhetherTheyOutliveBatty() {
        #expect(HostSocketTransport(client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard)).keepsRunningAfterQuit == true)
        #expect(InProcessPTYTransport().keepsRunningAfterQuit == false)
    }

    @Test func restoredTabFallsBackToo() {
        let (bridge, helper, local, _) = makeFallbackBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.attach)
        helper.emit(.unavailable("no helper"))
        guard case .start? = local.calls.first else {
            Issue.record("expected a fresh in-process start")
            return
        }
    }

    @Test func noFallbackOnceOutputHasArrived() {
        let (bridge, helper, local, sink) = makeFallbackBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        helper.emit(.output(Data("$ ".utf8)))
        helper.emit(.unavailable("gone"))
        #expect(local.calls.isEmpty)
        #expect(sink.calls.last == .finish(127, 0))
    }

    // MARK: - The waiting line (#1110)

    private static let waitingLine = FakeSurfaceSink.Call.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.waitingMessage))
    private static let clearedScreen = FakeSurfaceSink.Call.receive(Data("\u{1B}[H\u{1B}[J".utf8))

    @Test func theWaitingLineIsClearedBeforeAReplay() {
        let (bridge, helper, _, sink) = makeFallbackBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.showWaiting()
        bridge.showWaiting()
        #expect(sink.calls == [Self.waitingLine])
        bridge.resolveRestore(.attach)
        helper.emit(.snapshot(Data("screen".utf8)))
        helper.emit(.attached)
        helper.emit(.output(Data("o".utf8)))
        #expect(sink.calls.filter { $0 != .wait } == [Self.waitingLine, Self.clearedScreen, .replay(Data("screen".utf8)), .receive(Data("o".utf8))])
    }

    /// The line isn't output: what was typed still reaches the new shell.
    @Test func theWaitingLineIsClearedBeforeTheFallback() {
        let (bridge, helper, local, sink) = makeFallbackBridge()
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleWrite(Data("typed".utf8))
        bridge.showWaiting()
        helper.emit(.unavailable("no answer"))
        #expect(bridge.isOnFallback)
        #expect(inputs(of: local) == Data("typed".utf8))
        #expect(sink.calls == [Self.waitingLine, Self.clearedScreen, .receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.fallbackMessage))])
        bridge.showWaiting()
        #expect(sink.calls.count == 3)
    }

    @Test func noWaitingLineOnceOutputArrived() {
        for event in [TransportEvent.output(Data("$ ".utf8)), .snapshot(Data("s".utf8)), .attached] {
            let (bridge, helper, _, sink) = makeFallbackBridge()
            bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            helper.emit(event)
            let before = sink.calls
            bridge.showWaiting()
            #expect(sink.calls == before)
        }
        let (closed, _, _, sink) = makeFallbackBridge()
        closed.close()
        closed.showWaiting()
        #expect(sink.calls.isEmpty)
    }

    @Test func aRestoredTabsFallbackSaysItsProgramMayStillRun() {
        let (bridge, helper, _, sink) = makeFallbackBridge(mode: .restore)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.resolveRestore(.fresh)
        helper.emit(.unavailable("no answer"))
        #expect(sink.calls == [.receive(HostTerminalBridge.dimmedLine(HostTerminalBridge.restoredFallbackMessage))])
    }

    @Test func inputSentToAnUnreachableHelperGoesToTheFallback() {
        let (bridge, helper, local, _) = makeFallbackBridge()
        bridge.handleWrite(Data("held,".utf8))
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        bridge.handleWrite(Data("sent".utf8))
        #expect(inputs(of: helper) == Data("held,sent".utf8))
        helper.emit(.unavailable("no helper"))
        #expect(inputs(of: local) == Data("held,sent".utf8))
        bridge.handleWrite(Data("!".utf8))
        #expect(inputs(of: local) == Data("held,sent!".utf8))
    }
}
