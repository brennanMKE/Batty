// HostTerminalBridgeListenTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

/// A restored Tab that hasn't been shown: it is attached, hears the bells and
/// notifications, and draws nothing (#1156).
nonisolated struct HostTerminalBridgeListenTests {
    final class Harness: @unchecked Sendable {
        let tabID = UUID()
        let transport: FakeTransport
        /// The shell in Batty, for a helper that can't be reached.
        let local = FakeTransport()
        let sink = FakeSurfaceSink()
        let clock = TestClock()
        let announced = AsyncMailbox<Void>()
        let answers = AsyncMailbox<Bool>()
        let program = AsyncMailbox<HostProgramEvent>()
        let bridge: HostTerminalBridge

        init(keepsRunningAfterQuit: Bool = true, outcome: HostTerminalBridge.RestoreOutcome? = .attach, fallback: Bool = false) {
            let shell: @Sendable () -> any TerminalTransport = { [local] in local }
            transport = FakeTransport(keepsRunningAfterQuit: keepsRunningAfterQuit)
            let inputs = HostSpawnInputs(tabID: tabID, paneID: nil, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: [:], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")
            bridge = HostTerminalBridge(tabID: tabID, inputs: inputs, transport: transport, mode: .restore, fallback: fallback ? shell : nil)
            bridge.setSink(sink)
            let (announced, program) = (announced, program)
            bridge.observeAlerts(clock: clock) { announced.put(()) }
            bridge.observeProgram { program.put($0) }
            if let outcome { bridge.resolveRestore(outcome) }
        }

        @discardableResult
        func listen() -> Bool {
            let answers = answers
            return bridge.startListening { answers.put($0) }
        }

        /// Listens, past a snapshot of `screen`.
        func listening(_ screen: String = "") {
            #expect(listen())
            if !screen.isEmpty { emit(.snapshot(Data(screen.utf8))) }
            emit(.attached)
            #expect(answers.buffered == [true])
        }

        func emit(_ event: TransportEvent) { transport.emit(event) }
        func output(_ text: String) { emit(.output(Data(text.utf8))) }
        func show() { bridge.handleResize(cols: 100, rows: 30, xpixel: 0, ypixel: 0) }
    }

    static let done = TerminalAlert.notification(title: "", body: "done")

    @Test func anUnshownRestoredTabAttachesWithoutAResize() {
        let harness = Harness()
        harness.listening("screen")
        #expect(harness.transport.calls == [.attach(harness.tabID)])
        #expect(!harness.bridge.isStarted)
        #expect(!harness.listen(), "it listens already")
        #expect(harness.transport.calls.count == 1)
    }

    @Test(arguments: [nil, .fresh, .exited(status: 0)] as [HostTerminalBridge.RestoreOutcome?])
    func onlyARunningProgramIsListenedTo(outcome: HostTerminalBridge.RestoreOutcome?) {
        let harness = Harness(outcome: outcome)
        #expect(!harness.listen())
        #expect(harness.transport.calls.isEmpty)
        #expect(harness.answers.buffered.isEmpty)
    }

    @Test func aShownTabDoesNotListen() {
        let harness = Harness()
        harness.show()
        #expect(!harness.listen())
        #expect(harness.transport.calls == [.attach(harness.tabID), .resize(100, 30)])
    }

    @Test func aBellWhileListeningReachesTheTab() {
        let harness = Harness()
        harness.listening()
        harness.output("a\u{07}")
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func aNotificationSplitAcrossReadsArrivesOnce() {
        let harness = Harness()
        harness.listening("$ ")
        for part in ["\u{1B}]", "9;do", "ne", "\u{07}"] { harness.output(part) }
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [Self.done])
    }

    @Test func alertsInTheFirstSnapshotStayQuiet() {
        let harness = Harness()
        harness.listening("a\u{07}\u{1B}]9;done\u{07}\u{1B}]0;ti")
        // The end of a title that the snapshot had begun is no bell.
        harness.output("tle\u{07}")
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
        harness.output("\u{07}")
        #expect(harness.bridge.takeAlerts() == [.bell])
    }

    @Test func nothingIsDrawnWhileListening() {
        let harness = Harness()
        harness.bridge.showWaiting()
        let before = harness.sink.calls
        harness.listening("screen")
        harness.output("more\u{07}")
        #expect(harness.sink.calls == before)
        #expect(harness.bridge.awaitsRestoredScreen)
    }

    @Test func firstShowingAttachesAgainThenResizes() {
        let harness = Harness()
        harness.listening("old")
        harness.output("new\u{07}")
        harness.show()
        #expect(harness.transport.calls == [.attach(harness.tabID), .attach(harness.tabID), .resize(100, 30)])
        harness.emit(.snapshot(Data("oldnew\u{07}".utf8)))
        harness.emit(.attached)
        harness.output("live")
        #expect(harness.sink.calls.filter { $0 != .wait } == [.replay(Data("oldnew\u{07}".utf8)), .receive(Data("live".utf8))])
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(harness.announced.buffered.count == 1)
    }

    /// The helper sent it before it got the second attach, so it is in the
    /// snapshot too.
    @Test func outputInFlightAtTheFirstShowingIsDrawnOnceAndRingsOnce() {
        let harness = Harness()
        harness.listening("a")
        harness.show()
        harness.output("b\u{07}\u{1B}]9;do")
        harness.output("ne\u{07}")
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.takeAlerts() == [.bell, Self.done])
        harness.emit(.snapshot(Data("ab\u{07}\u{1B}]9;done\u{07}".utf8)))
        harness.emit(.attached)
        #expect(harness.sink.calls.filter { $0 != .wait } == [.replay(Data("ab\u{07}\u{1B}]9;done\u{07}".utf8))])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// The transport can still hand an event to what listened, while the
    /// showing is on its way to the helper.
    @Test func aBellDuringTheCallThatShowsTheTabIsHeard() {
        let harness = Harness()
        harness.listening("a")
        harness.transport.beforeAttach = { [unowned harness] in harness.output("\u{07}") }
        harness.show()
        #expect(harness.bridge.takeAlerts() == [.bell])
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func anEmptySnapshotStillStartsDrawing() {
        let harness = Harness()
        harness.listening()
        harness.show()
        harness.emit(.attached)
        harness.output("x")
        #expect(harness.sink.calls.filter { $0 != .wait } == [.receive(Data("x".utf8))])
    }

    @Test func aSizeDuringTheFirstAttachWaitsForIt() {
        let harness = Harness()
        #expect(harness.listen())
        harness.emit(.snapshot(Data("a".utf8)))
        harness.show()
        #expect(harness.transport.calls == [.attach(harness.tabID)])
        harness.emit(.attached)
        #expect(harness.transport.calls == [.attach(harness.tabID), .attach(harness.tabID), .resize(100, 30)])
        #expect(harness.answers.buffered == [true])
        #expect(harness.sink.calls.isEmpty)
        harness.emit(.snapshot(Data("a".utf8)))
        harness.emit(.attached)
        #expect(harness.sink.calls.first == .replay(Data("a".utf8)))
    }

    @Test func inputHeldWhileListeningGoesOutAtTheFirstShowing() {
        let harness = Harness()
        harness.listening()
        harness.bridge.handleWrite(Data("ls\r".utf8))
        #expect(harness.transport.calls.count == 1)
        harness.show()
        #expect(harness.transport.calls.last == .input(Data("ls\r".utf8)))
    }

    @Test func aProgramThatEndsUnseenIsReportedOnce() {
        let harness = Harness()
        harness.listening()
        harness.output("bye")
        harness.emit(.exited(status: 3, runtimeMilliseconds: 9))
        #expect(harness.program.buffered == [.attached, .exited(status: 3, isLate: false)])
        #expect(harness.sink.calls.isEmpty)
        // Still there when the user comes: drawn as it always was.
        harness.show()
        harness.emit(.snapshot(Data("bye".utf8)))
        harness.emit(.attached)
        harness.emit(.exited(status: 3, runtimeMilliseconds: 9))
        #expect(harness.sink.calls.filter { $0 != .wait } == [.replay(Data("bye".utf8)), .finish(3, 9)])
    }

    @Test func anExitInFlightAtTheFirstShowingIsReportedOnce() {
        let harness = Harness()
        harness.listening()
        harness.show()
        harness.emit(.exited(status: 0, runtimeMilliseconds: 9))
        #expect(harness.sink.calls.isEmpty)
        harness.emit(.snapshot(Data("bye".utf8)))
        harness.emit(.attached)
        harness.emit(.exited(status: 0, runtimeMilliseconds: 9))
        #expect(harness.sink.calls.filter { $0 != .wait } == [.replay(Data("bye".utf8)), .finish(0, 9)])
    }

    @Test(arguments: [TransportEvent.failed("lost"), .unavailable("no helper")], [false, true])
    func aFailureLeavesTheTabAsBefore(event: TransportEvent, wasAttached: Bool) {
        let harness = Harness()
        if wasAttached { harness.listening() } else { harness.listen() }
        harness.emit(event)
        #expect(harness.answers.buffered == [wasAttached])
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.program.buffered == (wasAttached ? [.attached, .lost(mayRun: true, pid: nil)] : []))
        harness.show()
        #expect(harness.transport.calls == [.attach(harness.tabID), .attach(harness.tabID), .resize(100, 30)])
        // Nothing is on its way from the attach that failed.
        harness.output("x")
        #expect(harness.sink.calls == [.receive(Data("x".utf8))])
    }

    @Test func aReconnectWhileListeningGoesOnAndRingsNothingTwice() {
        let harness = Harness()
        harness.listening("a")
        harness.output("\u{07}\u{1B}]9;do")
        #expect(harness.bridge.takeAlerts() == [.bell])
        harness.emit(.reattaching)
        harness.show()
        #expect(harness.transport.calls.count == 1, "the client attaches it again itself")
        harness.emit(.snapshot(Data("a\u{07}\u{1B}]9;done\u{07}".utf8)))
        harness.emit(.attached)
        #expect(harness.bridge.takeAlerts().isEmpty)
        #expect(harness.transport.calls.suffix(2) == [.attach(harness.tabID), .resize(100, 30)])
        #expect(harness.sink.calls.isEmpty)
    }

    @Test func aReconnectDuringTheFirstShowingDrawsOnce() {
        let harness = Harness()
        harness.listening("a")
        harness.show()
        harness.emit(.snapshot(Data("hal".utf8)))
        harness.emit(.reattaching)
        harness.emit(.snapshot(Data("a".utf8)))
        harness.emit(.attached)
        #expect(harness.sink.calls.filter { $0 != .wait } == [.discard, .replay(Data("\u{1B}ca".utf8))])
    }

    /// The whole reconnect happens between the first showing's decision to
    /// attach and its attach, which the helper then answers too (#1302).
    private func shown(whileReconnecting events: [TransportEvent], then answer: [TransportEvent]) -> [FakeSurfaceSink.Call] {
        let harness = Harness()
        harness.listening("a")
        harness.transport.beforeAttach = { [unowned harness] in
            harness.emit(.reattaching)
            events.forEach(harness.emit)
        }
        harness.show()
        answer.forEach(harness.emit)
        #expect(harness.transport.calls.filter { $0 == .attach(harness.tabID) }.count == 2)
        return harness.sink.calls.filter { $0 != .wait }
    }

    private static func snapshot(_ text: String) -> TransportEvent { .snapshot(Data(text.utf8)) }

    @Test func aReconnectDuringTheCallThatShowsTheTabDrawsTheScreenOnce() {
        let calls = shown(whileReconnecting: [Self.snapshot("a"), .attached], then: [Self.snapshot("a"), .attached])
        let screen = FakeSurfaceSink.Call.replay(Data("\u{1B}ca".utf8))
        #expect(calls == [.discard, screen, .discard, screen])
    }

    @Test func outputAfterAReconnectDuringThatCallIsDrawnOnce() {
        let calls = shown(whileReconnecting: [.attached, .output(Data("b".utf8))], then: [Self.snapshot("b"), .attached])
        #expect(calls == [.receive(Data("b".utf8)), .discard, .replay(Data("\u{1B}cb".utf8))])
    }

    @Test func theSecondScreenInChunksIsOneReplay() {
        let calls = shown(whileReconnecting: [Self.snapshot("a"), .attached], then: [Self.snapshot("a"), Self.snapshot("b"), .attached])
        #expect(calls == [.discard, .replay(Data("\u{1B}ca".utf8)), .discard, .replay(Data("\u{1B}cab".utf8))])
    }

    @Test(arguments: [false, true])
    func closingOrQuittingAnswersTheQueue(quits: Bool) {
        let harness = Harness()
        harness.listen()
        if quits { harness.bridge.detach() } else { harness.bridge.close() }
        #expect(harness.answers.buffered == [false])
        #expect(harness.transport.calls == [.attach(harness.tabID), quits ? .detach : .close])
        harness.emit(.attached)
        harness.output("\u{07}")
        #expect(harness.answers.buffered == [false])
        #expect(harness.announced.buffered.isEmpty)
    }

    @Test func aFloodKeepsOneHopPending() {
        let harness = Harness()
        harness.listening()
        for _ in 0..<500 { harness.output("\u{07}") }
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [.bell])
    }

    /// The parser that ends the wait for a restored Tab's text runs only once it is drawn.
    @Test func theScreenIsAwaitedFromTheFirstShowing() async {
        let harness = Harness()
        harness.listening("a")
        harness.show()
        harness.emit(.snapshot(Data("a".utf8)))
        harness.emit(.attached)
        await restoredScreensParsed()
        #expect(!harness.bridge.awaitsRestoredScreen)
    }
}
