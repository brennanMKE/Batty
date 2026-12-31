// CommandRunRestoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import HostProtocol
import Testing

/// What is known of a Tab's command after a relaunch (#1268).
@MainActor
struct CommandRunRestoreTests {
    private typealias Command = HostLayoutSnapshot.Command
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let pid: Int32 = 4711

    private func info(_ state: HostSessionInfo.State, pid: Int32 = 4711, id: UUID = UUID(), createdAt: Date = Date(timeIntervalSinceReferenceDate: 799_999_999)) -> HostSessionInfo {
        HostSessionInfo(id: id, pid: pid, cols: 80, rows: 24, createdAt: createdAt, state: state)
    }

    private func restored(_ command: Command, clock: TestClock = TestClock()) throws -> CommandRunTracker {
        let tracker = CommandRunTracker(clock: clock)
        let data = try JSONEncoder().encode(command)
        tracker.restore(try JSONDecoder().decode(Command.self, from: data))
        return tracker
    }

    private var running: Command { Command(state: .running, startedAt: start, pid: pid) }
    private var typed: Command { Command(state: .running, typed: true, startedAt: start, pid: pid) }
    private let endedUnseen = CommandRunPhase.exited(exitCode: nil, durationNanos: nil, endedAt: nil)

    // MARK: What the helper says

    @Test func aRunningCommandIsRunningSinceItsStart() throws {
        let tracker = try restored(running)
        #expect(tracker.phase == .unknown)
        #expect(tracker.asksHelper)
        tracker.helperAnswered(info(.running))
        #expect(tracker.phase == .running(startedAt: start))
        #expect(tracker.asksHelper, "it isn't attached, so its end has to be asked for")
        #expect(tracker.command == nil)
        #expect(tracker.record(programPID: nil) == running)
    }

    @Test func aCommandThatEndedWhileBattyWasClosedHasItsCodeAndNoTimes() throws {
        let tracker = try restored(running)
        tracker.helperAnswered(info(.exited(status: 7)))
        #expect(tracker.phase == .exited(exitCode: 7, durationNanos: nil, endedAt: nil))
        #expect(!tracker.asksHelper)
    }

    @Test(arguments: [HostSessionInfo.State.running, .exited(status: 0), nil])
    func aLostTerminalOrAnotherProcessNeverGivesACode(_ state: HostSessionInfo.State?) throws {
        let tracker = try restored(running)
        tracker.helperAnswered(state.map { info($0, pid: 99) })
        #expect(tracker.phase == endedUnseen)
    }

    @Test func withoutAPidTheHelpersTerminalProvesNothing() throws {
        let command = Command(state: .running, startedAt: start)
        let tracker = try restored(command)
        tracker.helperAnswered(info(.running))
        #expect(tracker.phase == .unknown)
        #expect(!tracker.asksHelper)
        // The attached process isn't known to be the command's either.
        #expect(tracker.record(programPID: 99) == command)
        tracker.programEvent(.exited(status: 0, isLate: false))
        #expect(tracker.phase == endedUnseen)

        let gone = try restored(command)
        gone.helperAnswered(nil)
        #expect(gone.phase == endedUnseen)
    }

    @Test func aTypedCommandIsNotKnownWhileItsShellRuns() throws {
        let tracker = try restored(typed)
        tracker.helperAnswered(info(.running))
        #expect(tracker.phase == .unknown)
        #expect(!tracker.asksHelper)
        #expect(tracker.record(programPID: pid) == typed)
        // The end of some earlier command in the replay.
        tracker.commandFinished(exitCode: 0, durationNanos: 1)
        #expect(tracker.phase == .unknown)
        tracker.programEvent(.exited(status: 5, isLate: false))
        #expect(tracker.phase == endedUnseen, "5 is the shell's status")

        let ended = try restored(typed)
        ended.helperAnswered(info(.exited(status: 5)))
        #expect(ended.phase == endedUnseen)
    }

    @Test func aCommandThatNeverStartedWasNotRun() throws {
        let tracker = try restored(Command(state: .pending))
        #expect(tracker.phase == .unknown)
        #expect(tracker.record(programPID: nil) == Command(state: .pending))
        tracker.helperAnswered(nil)
        #expect(tracker.phase == .notRun)
        #expect(try restored(Command(state: .pending, typed: true)).phase == .notRun)
    }

    /// Its terminal was there, so it did start.
    @Test func aClosingTerminalIsNotACommandThatNeverRan() throws {
        let tracker = try restored(Command(state: .pending))
        tracker.helperAnswered(info(.closing))
        #expect(tracker.phase == endedUnseen)
    }

    /// A helper that couldn't read its handoff keeps the program under a new id,
    /// and a new shell can have the Tab's.
    @Test(arguments: [nil, 99] as [Int32?])
    func aProgramKeptUnderAnotherIdHasNotEnded(_ shell: Int32?) throws {
        let tracker = try restored(running)
        tracker.helperAnswered(shell.map { info(.running, pid: $0) }, others: [pid])
        #expect(tracker.phase == .unknown)
        #expect(!tracker.asksHelper)
    }

    @Test func aHelperThatStopsAnsweringIsNotStillRunning() throws {
        let clock = TestClock(now: start)
        let tracker = try restored(running, clock: clock)
        tracker.helperAnswered(info(.running))
        tracker.helperDidNotAnswer()
        #expect(tracker.phase == .unknown)
        #expect(tracker.asksHelper)
        #expect(tracker.mayBeRunning, "closing its Tab still asks")
        #expect(tracker.record(programPID: nil) == running)
        // Shown meanwhile: the same program, now heard directly.
        tracker.programEvent(.attached)
        #expect(tracker.phase == .running(startedAt: start))
        tracker.helperDidNotAnswer()
        #expect(tracker.phase.isRunning)
        tracker.programEvent(.exited(status: 6, isLate: true))
        #expect(tracker.phase == .exited(exitCode: 6, durationNanos: nil, endedAt: nil))
    }

    @Test func aResultIsNeverChanged() throws {
        let command = Command(state: .exited, endedAt: start, durationNanos: 2_000_000_000, exitCode: 3)
        let expected = CommandRunPhase.exited(exitCode: 3, durationNanos: 2_000_000_000, endedAt: start)
        let tracker = try restored(command)
        #expect(tracker.phase == expected)
        // The new shell in its Tab.
        for state in [HostSessionInfo.State.running, .exited(status: 0)] { tracker.helperAnswered(info(state)) }
        tracker.helperAnswered(nil)
        tracker.programEvent(.exited(status: 0, isLate: false))
        tracker.programEvent(.lost(mayRun: true, pid: 1))
        tracker.surfaceAttached()
        #expect(tracker.exitReported(token: UUID(), status: 0) == false)
        #expect(tracker.phase == expected)
        #expect(tracker.record(programPID: 1) == command)
    }

    // MARK: What the bridge says

    @Test func theEndOfAnAttachedCommandHasItsDuration() async throws {
        let clock = TestClock(now: start)
        let tracker = try restored(running, clock: clock)
        tracker.helperAnswered(info(.running))
        tracker.programEvent(.attached)
        #expect(!tracker.asksHelper)
        await clock.advance(by: .seconds(90))
        tracker.programEvent(.exited(status: 2, isLate: false))
        #expect(tracker.phase == .exited(exitCode: 2, durationNanos: 90_000_000_000, endedAt: clock.now))
    }

    @Test func anEndFoundAtTheAttachHasNoDuration() throws {
        let tracker = try restored(running)
        tracker.helperAnswered(info(.running))
        tracker.programEvent(.attached)
        tracker.programEvent(.exited(status: 2, isLate: true))
        #expect(tracker.phase == .exited(exitCode: 2, durationNanos: nil, endedAt: nil))
    }

    /// The wrapper's report also rings the Bell Feed, so it has to come first.
    @Test func aCommandOfThisLaunchEndsWithItsReport() throws {
        let tracker = CommandRunTracker(clock: TestClock())
        let token = UUID()
        tracker.beginWrapped(command: "make", token: token)
        tracker.surfaceAttached()
        tracker.programEvent(.exited(status: 3, isLate: false))
        #expect(tracker.phase.isRunning)
        #expect(tracker.exitReported(token: token, status: 3))
    }

    @Test func aLostHelperIsAskedAgain() throws {
        let tracker = CommandRunTracker(clock: TestClock(now: start))
        tracker.beginWrapped(command: "make", token: UUID())
        tracker.surfaceAttached()
        tracker.programEvent(.lost(mayRun: true, pid: pid))
        #expect(tracker.phase == .unknown)
        #expect(tracker.record(programPID: nil) == running)
        tracker.helperAnswered(info(.running))
        #expect(tracker.phase == .running(startedAt: start))
        tracker.helperAnswered(nil)
        #expect(tracker.phase == endedUnseen)
    }

    @Test func aProgramLostInThisProcessHasEnded() {
        let tracker = CommandRunTracker(clock: TestClock())
        tracker.beginWrapped(command: "make", token: UUID())
        tracker.surfaceAttached()
        tracker.programEvent(.lost(mayRun: false, pid: nil))
        #expect(tracker.phase == endedUnseen)
    }

    private nonisolated final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [HostProgramEvent] = []
        var all: [HostProgramEvent] { lock.withLock { stored } }
        func add(_ event: HostProgramEvent) { lock.withLock { stored.append(event) } }
    }

    private func makeBridge(_ transport: FakeTransport, mode: HostTerminalBridge.Mode, fallback: FakeTransport? = nil) -> (TabRuntime, HostTerminalBridge, Events) {
        var makeFallback: (@Sendable () -> any TerminalTransport)?
        if let fallback { makeFallback = { fallback } }
        let tab = TabRuntime(hostBridgeFactory: HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: mode, fallback: makeFallback)
        })
        let events = Events()
        tab.hostBridge!.observeProgram { events.add($0) }
        tab.hostBridge!.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        return (tab, tab.hostBridge!, events)
    }

    @Test func theBridgeTellsWhetherTheEndWasSeen() {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        transport.shellPID = pid
        let (tab, bridge, events) = makeBridge(transport, mode: .restore)
        bridge.resolveRestore(.attach)
        #expect(bridge.programPID == pid)
        transport.emit(.attached)
        transport.emit(.output(Data("x".utf8)))
        transport.emit(.exited(status: 4, runtimeMilliseconds: 1))
        #expect(events.all == [.attached, .exited(status: 4, isLate: false)])

        let early = FakeTransport(keepsRunningAfterQuit: true)
        let (other, second, seen) = makeBridge(early, mode: .restore)
        second.resolveRestore(.attach)
        early.emit(.snapshot(Data("batty".utf8)))
        early.emit(.attached)
        early.emit(.exited(status: 4, runtimeMilliseconds: 1))
        #expect(seen.all == [.attached, .exited(status: 4, isLate: true)])

        // Ended while the Mac slept, found when the connection came back.
        let slept = FakeTransport(keepsRunningAfterQuit: true)
        let (third, thirdBridge, late) = makeBridge(slept, mode: .restore)
        thirdBridge.resolveRestore(.attach)
        slept.emit(.attached)
        slept.emit(.output(Data("x".utf8)))
        slept.emit(.reattaching)
        slept.emit(.attached)
        slept.emit(.exited(status: 4, runtimeMilliseconds: 1))
        #expect(late.all == [.attached, .attached, .exited(status: 4, isLate: true)])
        withExtendedLifetime((tab, other, third)) {}
    }

    @Test(arguments: [HostTerminalBridge.RestoreOutcome.exited(status: 7), .fresh])
    func theBridgeSaysNothingOfAShellThatTookThePlace(_ outcome: HostTerminalBridge.RestoreOutcome) {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        transport.shellPID = 12
        let (tab, bridge, events) = makeBridge(transport, mode: .restore)
        bridge.resolveRestore(outcome)
        if case .exited(let status) = outcome {
            transport.emit(.attached)
            transport.emit(.exited(status: status, runtimeMilliseconds: 1))
        }
        transport.emit(.output(Data("$ ".utf8)))
        transport.emit(.exited(status: 0, runtimeMilliseconds: 1))
        transport.emit(.failed("lost"))
        #expect(events.all.isEmpty)
        #expect(bridge.programPID == nil)
        withExtendedLifetime(tab) {}
    }

    @Test func aFallbackTellsThatTheProgramIsLostAndNothingOfItsShell() {
        let transport = FakeTransport(keepsRunningAfterQuit: true), local = FakeTransport()
        transport.shellPID = pid
        let (tab, bridge, events) = makeBridge(transport, mode: .restore, fallback: local)
        bridge.resolveRestore(.attach)
        transport.emit(.unavailable("no helper"))
        local.emit(.output(Data("$ ".utf8)))
        local.emit(.exited(status: 0, runtimeMilliseconds: 1))
        #expect(events.all == [.lost(mayRun: true, pid: pid)])
        #expect(bridge.programPID == nil)
        withExtendedLifetime(tab) {}
    }

    @Test func onlyTheHelpersProcessIsNamed() {
        let local = FakeTransport(keepsRunningAfterQuit: false)
        local.shellPID = 12
        let (tab, bridge, events) = makeBridge(local, mode: .start)
        #expect(bridge.programPID == nil)
        local.emit(.failed("lost"))
        #expect(events.all == [.lost(mayRun: false, pid: 12)])
        withExtendedLifetime(tab) {}
    }

    // MARK: The layout file

    private func tabs(_ store: AppStateStore) -> [TabRuntime] {
        store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs)
    }

    private func capture(_ store: AppStateStore) throws -> HostLayoutSnapshot {
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return decoded
    }

    private let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)

    @Test func aCommandComesBackOverTwoRelaunches() async throws {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        transport.shellPID = pid
        let secret = "deploy --token hunter2"
        let store = AppStateStore()
        let tab = TabRuntime(command: secret, commandRunClock: TestClock(now: start), hostBridgeFactory: HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport)
        })
        let shell = try #require(tabs(store).first)
        store.windows[0].sessions[0].tree.allPanes[0].adoptRestoredTab(tab)
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        tab.startWrappedCommand()

        let first = try capture(store)
        let json = String(decoding: try first.encoded(), as: UTF8.self)
        #expect(!json.contains("hunter2"))
        #expect(!json.contains("deploy"))
        #expect(!json.contains(try tab.renderedExitToken().uuidString))
        #expect(json.components(separatedBy: "\"command\"").count == 2, "only the Tab with a command, once")
        #expect(first.windows[0].sessions[0].layout.panes[0].tabs.map(\.command) == [nil, running])

        let second = AppStateStore(layoutSnapshot: first)
        second.hostRestore.apply([info(.running, id: shell.id), info(.running, id: tab.id)], client: client, store: second)
        #expect(tabs(second).map(\.commandRun.phase) == [.none, .running(startedAt: start)])
        #expect(tabs(second)[1].needsConfirmClose)
        #expect(tabs(second)[1].runningTrackedCommand == nil)

        let third = AppStateStore(layoutSnapshot: try capture(second))
        third.hostRestore.apply([info(.exited(status: 7), id: tab.id)], client: client, store: third)
        let result = CommandRunPhase.exited(exitCode: 7, durationNanos: nil, endedAt: nil)
        #expect(tabs(third).map(\.commandRun.phase) == [.none, result])
        #expect(!tabs(third)[1].needsConfirmClose)

        // The Tab has a new shell now, under the same id.
        let fourth = AppStateStore(layoutSnapshot: try capture(third))
        fourth.hostRestore.apply([info(.running, pid: 9, id: tab.id)], client: client, store: fourth)
        #expect(tabs(fourth).map(\.commandRun.phase) == [.none, result])
    }

    /// Batty crashed after the new shell started and before it saved the end.
    @Test func aShellThatReplacedTheCommandIsNotTakenForIt() throws {
        let id = UUID()
        let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: id, tabs: [HostLayoutSnapshot.Tab(id: id, command: running)])
        let session = HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session])]))
        store.hostRestore.apply([info(.running, pid: 9, id: id)], client: client, store: store)
        #expect(tabs(store).map(\.commandRun.phase) == [endedUnseen])
    }

    @Test func noAnswerKeepsWhatWasSaved() throws {
        let id = UUID()
        let pane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: id, tabs: [HostLayoutSnapshot.Tab(id: id, command: running)])
        let session = HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session])]))
        store.hostRestore.apply(nil, client: client, store: store)
        #expect(tabs(store).map(\.commandRun.phase) == [.unknown])
        #expect(try capture(store).windows[0].sessions[0].layout.panes[0].tabs.map(\.command) == [running])
    }

    @Test(arguments: ["1e300", "-5", "\"x\"", "null"])
    func anAbsurdDateIsNoDate(_ date: String) throws {
        let json = #"{"state":"exited","exitCode":3,"durationNanos":18446744073709551615,"endedAt":\#(date),"startedAt":\#(date)}"#
        let command = try JSONDecoder().decode(Command.self, from: Data(json.utf8))
        #expect(command == Command(state: .exited, durationNanos: .max, exitCode: 3))
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        tab.commandRun.restore(command)
        let reply = AppXPCService.paneStateReply(sessionID: UUID(), paneID: UUID(), tab: tab)
        #expect(reply.state == .exited)
        #expect(reply.exitCode == 3)
        #expect(reply.startedAt == nil)
        #expect(reply.endedAt == nil)
    }
}

/// `pane wait` and `pane state` on a Tab that came back and wasn't shown, with
/// a helper on the other end of a socket.
@MainActor
struct RestoredCommandXPCTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let tabID = UUID(), paneID = UUID()

    private struct Rig {
        let store: AppStateStore
        let clock: TestClock
        let client: HostClient
        let helper: TestFrameClient
        let service: AppXPCService
    }

    private func rig(_ command: HostLayoutSnapshot.Command, first: HostSessionInfo.State?) -> Rig {
        let pane = HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID, command: command)])
        let session = HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: true, colorIndex: 1, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: .pane(pane))
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot(windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session])]))
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        opener.helper.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: "test", helperPID: 4242)))
        client.start()
        store.hostRestore.apply(first.map { [info($0)] }, client: client, store: store)
        let clock = TestClock()
        let service = AppXPCService(store: { store }, clock: clock, connectionRegistry: nil, resolvedShell: { "/bin/zsh" }, commandWaitTab: { TabRuntimeCommandWaitTab(tab: $0, hostStore: TerminalHostStore()) })
        return Rig(store: store, clock: clock, client: client, helper: opener.helper, service: service)
    }

    private func info(_ state: HostSessionInfo.State) -> HostSessionInfo {
        HostSessionInfo(id: tabID, pid: 4711, cols: 80, rows: 24, createdAt: start, state: state)
    }

    private var running: HostLayoutSnapshot.Command { .init(state: .running, startedAt: start, pid: 4711) }

    private func call(_ rig: Rig, _ verb: String, _ payload: some Encodable) throws -> Task<XPCResponse, Never> {
        let request = try JSONEncoder().encode(XPCRequest(verb: verb, payload: try JSONEncoder().encode(payload)))
        return Task { @MainActor in
            let data: Data = await withCheckedContinuation { continuation in
                rig.service.perform(request, connectionID: nil) { continuation.resume(returning: $0) }
            }
            return (try? JSONDecoder().decode(XPCResponse.self, from: data)) ?? XPCResponse(ok: false, error: "undecodable")
        }
    }

    private func state(_ rig: Rig, byPane: Bool = false) throws -> Task<XPCResponse, Never> {
        try call(rig, XPCVerb.paneState, PaneStateRequest(paneID: byPane ? paneID : nil, tabID: byPane ? nil : tabID))
    }

    private func wait(_ rig: Rig, timeout: Double = 600) throws -> Task<XPCResponse, Never> {
        try call(rig, XPCVerb.paneWait, PaneWaitRequest(paneID: nil, tabID: tabID, waitTimeoutSeconds: timeout))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: XPCResponse) throws -> T {
        try JSONDecoder().decode(T.self, from: try #require(response.payload, "\(response.error ?? "")"))
    }

    /// Answers the next question, and returns what else came before it.
    @discardableResult
    private func answer(_ rig: Rig, _ list: [HostSessionInfo]) async -> [HostMessage] {
        var others: [HostMessage] = []
        while let message = await rig.helper.next() {
            if message == .listSessions { break }
            others.append(message)
        }
        rig.helper.send(.sessions(list))
        return others
    }

    @Test(arguments: [false, true])
    func stateAsksTheHelperAndAttachesNothing(byPane: Bool) async throws {
        let rig = rig(running, first: .running)
        let first = try state(rig, byPane: byPane)
        await answer(rig, [info(.running)])
        let still = try decode(PaneStateReply.self, await first.value)
        #expect(still.state == .running)
        #expect(still.startedAt == start.formatted(Date.ISO8601FormatStyle()))
        #expect(still.command == nil)

        // It ended meanwhile, and no one was attached to hear it.
        let second = try state(rig, byPane: byPane)
        #expect(await answer(rig, [info(.exited(status: 7))]).isEmpty, "the Tab isn't attached or resized")
        let ended = try decode(PaneStateReply.self, await second.value)
        #expect(ended.state == .exited)
        #expect(ended.exitCode == 7)
        #expect(ended.durationMs == nil)
        #expect(ended.endedAt == nil)
        rig.helper.close()
    }

    @Test func waitReturnsTheCodeOfACommandThatEndedWhileBattyWasClosed() async throws {
        let rig = rig(running, first: .exited(status: 7))
        let reply = try decode(PaneWaitReply.self, try await wait(rig).value)
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == 7)
        #expect(reply.durationMs == nil)
        rig.helper.close()
    }

    @Test func waitLearnsTheEndByAsking() async throws {
        let rig = rig(running, first: .running)
        let task = try wait(rig)
        await answer(rig, [info(.running)])
        // The wait's own limit and the next question.
        #expect(await rig.clock.waitForSleepers(2))
        await rig.clock.advance(by: AppXPCService.helperAskInterval)
        await answer(rig, [info(.exited(status: 3))])
        let reply = try decode(PaneWaitReply.self, await task.value)
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == 3)
        rig.helper.close()
    }

    @Test func aTerminalThatIsGoneEndsTheWaitWithoutACode() async throws {
        let rig = rig(running, first: .running)
        let task = try wait(rig)
        await answer(rig, [])
        let reply = try decode(PaneWaitReply.self, await task.value)
        #expect(reply.waitResult == .exited)
        #expect(reply.exitCode == nil)
        rig.helper.close()
    }

    @Test func aHelperThatDoesNotAnswerIsAnErrorNotNone() async throws {
        let rig = rig(running, first: nil)
        let task = try state(rig)
        #expect(await rig.clock.waitForSleepers(1))
        await rig.clock.advance(by: AppXPCService.helperAnswerLimit)
        let response = await task.value
        #expect(!response.ok)
        #expect(response.error == "Batty can't tell whether the command of tab \(tabID.uuidString) still runs: its terminal helper hasn't answered yet; try again")

        // The late answer counts.
        await answer(rig, [info(.running)])
        let next = try state(rig)
        await answer(rig, [info(.running)])
        #expect(try decode(PaneStateReply.self, await next.value).state == .running)
        rig.helper.close()
    }

    /// It ran when Batty last heard of it, which says nothing about now.
    @Test func aRunningCommandIsNotReportedOnceTheHelperIsSilent() async throws {
        let rig = rig(running, first: .running)
        let task = try state(rig)
        #expect(await rig.clock.waitForSleepers(1))
        await rig.clock.advance(by: AppXPCService.helperAnswerLimit)
        let response = await task.value
        #expect(!response.ok)
        #expect(response.error?.hasSuffix("its terminal helper hasn't answered yet; try again") == true)
        rig.helper.close()
    }

    /// The helper is lost during the wait, and comes back with the result.
    @Test func aWaitAsksOnceItsHelperIsLost() async throws {
        let rig = rig(running, first: .running)
        let run = try #require(rig.store.tabRuntime(id: tabID)).commandRun
        run.programEvent(.attached)
        let task = try wait(rig)
        #expect(await rig.clock.waitForSleepers(1))
        run.programEvent(.lost(mayRun: true, pid: 4711))
        #expect(await rig.clock.waitForSleepers(2))
        await rig.clock.advance(by: AppXPCService.helperAskInterval)
        await answer(rig, [info(.exited(status: 3))])
        #expect(try decode(PaneWaitReply.self, await task.value).exitCode == 3)
        #expect(run.observerCount == 0)
        rig.helper.close()
    }

    /// Not only at its timeout.
    @Test func aWaitEndsWhenNothingCanBeLearnedAnyMore() async throws {
        let rig = rig(running, first: .running)
        let task = try wait(rig)
        await answer(rig, [info(.running)])
        #expect(await rig.clock.waitForSleepers(2))
        await rig.clock.advance(by: AppXPCService.helperAskInterval)
        await answer(rig, [HostSessionInfo(id: UUID(), pid: 4711, cols: 80, rows: 24, createdAt: start, state: .running)])
        let response = await task.value
        #expect(response.error?.hasSuffix("still runs, since Batty was reopened or lost its terminal helper") == true)
        rig.helper.close()
    }

    @Test func aTypedCommandIsAnErrorAtOnce() async throws {
        let rig = rig(.init(state: .running, typed: true, startedAt: start, pid: 4711), first: .running)
        let expected = "Batty can't tell whether the command of tab \(tabID.uuidString) still runs, since Batty was reopened or lost its terminal helper"
        #expect(try await state(rig).value.error == expected)
        #expect(try await wait(rig).value.error == expected)
        rig.helper.close()
    }
}
