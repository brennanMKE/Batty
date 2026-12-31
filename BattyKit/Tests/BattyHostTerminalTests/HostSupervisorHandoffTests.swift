// HostSupervisorHandoffTests.swift

@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

nonisolated final class RecordingFDControl: HostFDControl, @unchecked Sendable {
    private let lock = NSLock()
    var fds: [Int32] = []
    var children: [pid_t] = []
    var valid = true
    private(set) var cloexec: [(Int32, Bool)] = []
    private(set) var closed: [Int32] = []

    func listFDs() -> [Int32] { lock.withLock { fds } }
    func setCloseOnExec(_ fd: Int32, _ on: Bool) -> Bool { lock.withLock { cloexec.append((fd, on)) }; return true }
    func isValidTerminal(_ fd: Int32) -> Bool { lock.withLock { valid } }
    func close(_ fd: Int32) { lock.withLock { closed.append(fd) } }
    func childPIDs() -> [pid_t] { lock.withLock { children } }
    var cloexecCalls: [String] { lock.withLock { cloexec.map { "\($0.0)=\($0.1)" } } }
    var closedFDs: [Int32] { lock.withLock { closed } }
}

nonisolated struct HostSupervisorHandoffTests {
    private static func session(pid: pid_t, masterFD: Int32, exitStatus: Int32? = nil, closing: Bool = false, unclaimed: Date? = nil) -> HostHandoffState.Session {
        var modes = OutputModeTracker()
        modes.feed(Data("old output\r\n".utf8))
        return HostHandoffState.Session(id: UUID(), pid: pid, masterFD: masterFD, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1), startedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds, clientMetadata: nil, exitStatus: exitStatus, closing: closing, pendingInput: Data(), unclaimedDeadline: unclaimed, ring: .init(capacity: 64, contents: Data("old output\r\n".utf8), totalWritten: 12), modes: modes)
    }

    private static func state(_ sessions: [HostHandoffState.Session], terminations: [HostHandoffState.Termination] = []) -> HostHandoffState {
        HostHandoffState(writtenByHelperVersion: "test", protocolVersion: HostProtocolVersion.current, writtenAt: Date(), sessions: sessions, terminations: terminations)
    }

    private static func socketPair() -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        SIGPIPESuppression.apply(to: fds[0])
        SIGPIPESuppression.apply(to: fds[1])
        return (fds[0], fds[1])
    }

    @Test func exportThenResumeRestoresRegistryAndReplay() async throws {
        let a = SupervisorHarness()
        guard let client = await a.connectedClient(), let (id, pid) = await a.create(on: client), let shell = a.spawner.shell(0) else {
            Issue.record("setup")
            return
        }
        FakeShellReader.write(fd: shell.shellFD, "\u{1B}]2;handoff\u{07}MARKER-1\r\n")
        _ = await client.output(of: id, containing: "MARKER-1")
        client.close()
        _ = await a.event { $0 == .clientClosed }
        let state = try a.supervisor.sync { try a.supervisor.exportHandoff() }
        #expect(state.sessions.count == 1)
        let saved = state.sessions[0]
        let expectedReplay = saved.modes.replay(of: saved.ring.contents)

        var moved = state
        moved.sessions[0].masterFD = dup(saved.masterFD)
        let b = SupervisorHarness()
        let fdControl = RecordingFDControl()
        b.supervisor.sync { b.supervisor.resume(from: moved, fdControl: fdControl) }
        #expect(fdControl.cloexecCalls == ["\(moved.sessions[0].masterFD)=true"])
        guard let bClient = await b.connectedClient() else {
            Issue.record("no client")
            return
        }
        bClient.send(.listSessions)
        guard case .sessions(let list)? = await bClient.next(where: { if case .sessions = $0 { true } else { false } }) else {
            Issue.record("no list")
            return
        }
        #expect(list.map(\.id) == [id])
        #expect(list.first?.pid == pid)
        #expect(list.first?.title == "handoff")
        bClient.send(.attach(sessionID: id))
        var snapshot = Data()
        while let message = await bClient.next() {
            if case .snapshot(_, let bytes) = message { snapshot.append(bytes) }
            if case .attached = message { break }
        }
        #expect(snapshot == expectedReplay)
        bClient.send(.input(sessionID: id, Data("echo hi\n".utf8)))
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "echo hi")?.contains("echo hi") == true)
        bClient.close()
    }

    @Test func missedAlertsCrossAnExec() async throws {
        let missed = MissedAlerts(bellAt: Date(timeIntervalSince1970: 5), notification: .init(title: "", body: "ask", at: Date(timeIntervalSince1970: 6)))
        var saved = Self.session(pid: 4000, masterFD: -1, exitStatus: 0)
        saved.missedAlerts = missed
        let harness = SupervisorHarness()
        harness.supervisor.sync { harness.supervisor.resume(from: Self.state([saved]), fdControl: RecordingFDControl()) }
        #expect(try harness.supervisor.sync { try harness.supervisor.exportHandoff() }.sessions[0].missedAlerts == missed)
        let client = try #require(await harness.connectedClient())
        client.send(.attach(sessionID: saved.id))
        guard case .attached(let info)? = await client.next(where: { if case .attached = $0 { true } else { false } }) else {
            Issue.record("expected attached")
            return
        }
        #expect(info.missedAlerts == missed)
        client.close()
        _ = await harness.event { $0 == .clientClosed }
        #expect(try harness.supervisor.sync { try harness.supervisor.exportHandoff() }.sessions[0].missedAlerts == nil)
    }

    /// The helper is replaced while a program prints a sequence: the end of a
    /// title is no bell, and the end of a notification still is one.
    @Test(arguments: [("\u{1B}]0;tit", "le\u{07}", nil), ("\u{1B}]9;as", "k\u{07}", "ask")] as [(String, String, String?)])
    func aSequenceSplitAroundAnExecIsReadWhole(start: String, end: String, asked: String?) async throws {
        let harness = SupervisorHarness()
        let (master, shell) = Self.socketPair()
        defer { close(shell) }
        var saved = Self.session(pid: 4000, masterFD: master)
        saved.ring = .init(capacity: 64, contents: Data(("old output\r\n" + start).utf8), totalWritten: UInt64(12 + start.utf8.count))
        saved.modes.feed(Data(start.utf8))
        harness.supervisor.sync { harness.supervisor.resume(from: Self.state([saved]), fdControl: RecordingFDControl()) }
        FakeShellReader.write(fd: shell, end)
        #expect(await harness.event { if case .buffered = $0 { true } else { false } } != nil)
        let missed = harness.supervisor.sessionInfos.first?.missedAlerts
        #expect(missed?.notification?.body == asked)
        #expect(missed?.bellAt == nil)
    }

    /// #1272: the helper is replaced while Batty connects again. An older one
    /// hands no count over, and 0 would make Batty send everything twice.
    @Test(arguments: [true, false])
    func theInputCountSurvivesAHandoff(isHandedOver: Bool) async throws {
        let a = SupervisorHarness()
        let client = try #require(await a.connectedClient())
        let created = try #require(await a.create(on: client))
        let stream = UUID()
        client.send(.attach(sessionID: created.id, inputStream: HostInputStream(id: stream, isNew: true)))
        client.sendInput(Data("ls\r".utf8), to: created.id)
        #expect(await client.settle().isEmpty)
        client.close()
        _ = await a.event { $0 == .clientClosed }
        var state = try a.supervisor.sync { try a.supervisor.exportHandoff() }
        state.sessions[0].masterFD = dup(state.sessions[0].masterFD)
        #expect(state.sessions[0].inputReceived == 3)
        if !isHandedOver {
            state.sessions[0].inputStream = nil
            state.sessions[0].inputReceived = nil
        }
        let b = SupervisorHarness()
        b.supervisor.sync { b.supervisor.resume(from: state, fdControl: RecordingFDControl()) }
        let second = try #require(await b.connectedClient())
        // Unknown stays unknown, however often it is asked.
        for more in 0..<2 {
            second.send(.attach(sessionID: created.id, inputStream: HostInputStream(id: stream, isNew: false)))
            guard case .attached(let info)? = await second.next(where: { if case .attached = $0 { true } else { false } }) else {
                Issue.record("expected attached")
                return
            }
            #expect(info.inputReceived == (isHandedOver ? UInt64(3 + more) : nil))
            second.sendInput(Data("x".utf8), to: created.id)
        }
        second.close()
    }

    @Test func resumeReportsAShellThatExitedDuringHandoff() async {
        let (master, shellEnd) = Self.socketPair()
        defer { close(shellEnd) }
        let saved = Self.session(pid: 801, masterFD: master)
        let b = SupervisorHarness()
        b.supervisor.sync { b.supervisor.resume(from: Self.state([saved]), fdControl: RecordingFDControl()) }
        b.watcher.exit(801, status: 7)
        _ = await b.event { $0 == .reaped(saved.id, status: 7) }
        guard let client = await b.connectedClient() else { return }
        client.send(.attach(sessionID: saved.id))
        let exited = await client.next(where: { if case .exited = $0 { true } else { false } })
        guard case .exited(let info)? = exited else {
            Issue.record("no exited")
            return
        }
        #expect(info.status == 7)
        #expect(b.supervisor.sessionInfos.first?.state == .exited(status: 7))
        client.close()
    }

    @Test func resumeRearmsEscalationFromItsStage() async {
        let b = SupervisorHarness()
        let saved = Self.session(pid: 802, masterFD: -1, closing: true)
        let termination = HostHandoffState.Termination(pgid: 802, remainingSignals: [SIGKILL], dueAt: b.scheduler.now.addingTimeInterval(1))
        b.supervisor.sync { b.supervisor.resume(from: Self.state([saved], terminations: [termination]), fdControl: RecordingFDControl()) }
        #expect(b.supervisor.pendingTerminationCount == 1)
        b.scheduler.advance(by: 1)
        _ = await b.event { $0 == .signalled(pgid: 802, signal: SIGKILL) }
        b.signals.markGone(802)
        b.watcher.exit(802, status: 137)
        _ = await b.event { $0 == .dropped(saved.id) }
        #expect(b.signals.signals(to: 802) == [SIGKILL])
        #expect(b.supervisor.sessionInfos.isEmpty)
    }

    /// #1123: an update of the helper while a shell was closing.
    @Test func inputForAShellThatWaitsForAHandedOverOneReachesIt() async throws {
        let saved = Self.session(pid: 802, masterFD: -1, closing: true)
        let termination = HostHandoffState.Termination(pgid: 802, remainingSignals: [SIGKILL], dueAt: Date(timeIntervalSince1970: 1))
        let b = SupervisorHarness()
        b.supervisor.sync { b.supervisor.resume(from: Self.state([saved], terminations: [termination]), fdControl: RecordingFDControl()) }
        let client = try #require(await b.connectedClient())
        client.send(.create(HostCreate(sessionID: saved.id, spec: SupervisorHarness.spec())))
        client.sendInput(Data("ls\r".utf8), to: saved.id)
        #expect(await client.settle().isEmpty)
        #expect(b.spawner.spawned.isEmpty)
        b.signals.markGone(802)
        b.watcher.exit(802, status: 137)
        #expect(await b.event { if case .spawned(saved.id, _) = $0 { true } else { false } } != nil)
        let shell = try #require(b.spawner.shell(0))
        #expect(await FakeShellReader.read(fd: shell.shellFD, until: "\r") == "ls\r")
        client.close()
    }

    /// An older helper armed the grace timer for running terminals too.
    @Test func resumeDropsTheGraceTimerOfARunningTerminal() async {
        let (master, shellEnd) = Self.socketPair()
        defer { close(shellEnd) }
        let b = SupervisorHarness()
        let saved = Self.session(pid: 803, masterFD: master, unclaimed: b.scheduler.now.addingTimeInterval(5))
        b.supervisor.sync { b.supervisor.resume(from: Self.state([saved]), fdControl: RecordingFDControl()) }
        b.scheduler.advance(by: 3600)
        #expect(b.supervisor.sessionInfos.map(\.id) == [saved.id])
        #expect(b.signals.sent.isEmpty)
    }

    @Test func resumeRearmsItForAnExitedOne() async {
        let b = SupervisorHarness()
        let saved = Self.session(pid: 804, masterFD: -1, exitStatus: 0, unclaimed: b.scheduler.now.addingTimeInterval(5))
        b.supervisor.sync { b.supervisor.resume(from: Self.state([saved]), fdControl: RecordingFDControl()) }
        b.scheduler.advance(by: 4)
        #expect(b.supervisor.sessionInfos.map(\.id) == [saved.id])
        b.scheduler.advance(by: 1)
        #expect(await b.event { $0 == .dropped(saved.id) } != nil)
        #expect(b.supervisor.sessionInfos.isEmpty)
        #expect(b.signals.sent.isEmpty)
    }

    /// Hands over an ended terminal that had 6 of its 10 s left when
    /// `disturb` ran, and returns the time the state still gives it.
    private func unclaimedRest(_ disturb: (ManualHostScheduler) -> Void) async throws -> TimeInterval {
        let a = SupervisorHarness()
        let first = try #require(await a.connectedClient())
        let (id, pid) = try #require(await a.create(on: first))
        a.watcher.exit(pid, status: 0)
        #expect(await a.event { $0 == .reaped(id, status: 0) } != nil)
        first.close()
        #expect(await a.event { $0 == .clientClosed } != nil)
        let second = try #require(await a.connectedClient())
        second.send(.restoreComplete(claimed: []))
        second.send(.listSessions)
        #expect(await second.next(where: { if case .sessions = $0 { true } else { false } }) != nil)
        second.close()
        #expect(await a.event { $0 == .clientClosed } != nil)
        a.scheduler.advance(by: 4)
        disturb(a.scheduler)
        let state = try a.supervisor.sync { try a.supervisor.exportHandoff() }
        let deadline = try #require(state.sessions.first?.unclaimedDeadline)
        return deadline.timeIntervalSince(a.scheduler.now)
    }

    @Test func sleepBeforeAHandoffKeepsTheRestOfTheUnclaimedGrace() async throws {
        #expect(try await unclaimedRest { $0.sleepMac(for: 3600) } == 6)
    }

    @Test func aClockSetBackDoesNotKeepAnUnclaimedTerminal() async throws {
        #expect(try await unclaimedRest { $0.moveClock(by: -3600) } == 6)
    }

    @Test(arguments: [3600.0, -3600.0])
    func aTerminationInAHandoffGoesOnWithinItsNormalStep(clockJump: TimeInterval) async throws {
        let a = SupervisorHarness()
        let client = try #require(await a.connectedClient())
        let (id, pid) = try #require(await a.create(on: client))
        client.send(.close(sessionID: id))
        #expect(await a.event { $0 == .signalled(pgid: pid, signal: SIGHUP) } != nil)
        client.close()
        #expect(await a.event { $0 == .clientClosed } != nil)
        a.scheduler.advance(by: 1)
        a.scheduler.moveClock(by: clockJump)
        let state = try a.supervisor.sync { try a.supervisor.exportHandoff() }

        let b = SupervisorHarness()
        b.scheduler.moveClock(by: a.scheduler.now.timeIntervalSince(b.scheduler.now))
        b.supervisor.sync { b.supervisor.resume(from: state, fdControl: RecordingFDControl()) }
        b.scheduler.advance(by: 0.5)
        b.supervisor.sync {}
        #expect(b.signals.sent.isEmpty)
        b.scheduler.advance(by: 0.5)
        b.supervisor.sync {}
        #expect(b.signals.signals(to: pid) == [SIGTERM])
    }

    /// An older helper wrote plain dates, which a clock change moves.
    @Test func datesFromAnOlderHelperAreLimited() {
        let b = SupervisorHarness()
        let now = b.scheduler.now
        let late = Self.session(pid: 805, masterFD: -1, exitStatus: 0, unclaimed: now.addingTimeInterval(3600))
        let past = Self.session(pid: 806, masterFD: -1, exitStatus: 0, unclaimed: now.addingTimeInterval(-3600))
        b.supervisor.sync { b.supervisor.resume(from: Self.state([late, past]), fdControl: RecordingFDControl()) }
        b.scheduler.advance(by: 0)
        b.supervisor.sync {}
        #expect(b.supervisor.sessionInfos.map(\.id) == [late.id])
        b.scheduler.advance(by: 9)
        b.supervisor.sync {}
        #expect(b.supervisor.sessionInfos.map(\.id) == [late.id])
        b.scheduler.advance(by: 1)
        b.supervisor.sync {}
        #expect(b.supervisor.sessionInfos.isEmpty)
        #expect(b.signals.sent.isEmpty)
    }

    @Test func terminationDatesFromAnOlderHelperAreLimited() {
        let b = SupervisorHarness()
        let now = b.scheduler.now
        let sessions = [807, 808].map { Self.session(pid: $0, masterFD: -1, closing: true) }
        let terminations = [
            HostHandoffState.Termination(pgid: 807, remainingSignals: [SIGKILL], dueAt: now.addingTimeInterval(3600)),
            HostHandoffState.Termination(pgid: 808, remainingSignals: [SIGKILL], dueAt: now.addingTimeInterval(-3600)),
        ]
        b.supervisor.sync { b.supervisor.resume(from: Self.state(sessions, terminations: terminations), fdControl: RecordingFDControl()) }
        b.scheduler.advance(by: 0)
        b.supervisor.sync {}
        #expect(b.signals.signals(to: 808) == [SIGKILL])
        b.scheduler.advance(by: 1)
        b.supervisor.sync {}
        #expect(b.signals.signals(to: 807).isEmpty)
        b.scheduler.advance(by: 1)
        b.supervisor.sync {}
        #expect(b.signals.signals(to: 807) == [SIGKILL])
    }

    @Test func salvageKeepsAShellWithAValidMaster() async throws {
        let (master, shellEnd) = Self.socketPair()
        defer { close(shellEnd) }
        let b = SupervisorHarness(sizeOfAMaster: (cols: 132, rows: 43))
        let fdControl = RecordingFDControl()
        fdControl.children = [700]
        var warned: [Int] = []
        let result = b.supervisor.sync {
            // An ended shell's master is listed too, and is of no use.
            b.supervisor.salvage([.init(pid: 700, masterFD: master), .init(pid: 702, masterFD: 9_999)], fdControl: fdControl) { warned.append($0) }
        }
        #expect(result == .init(kept: 1, ended: 0))
        #expect(warned.isEmpty)
        #expect(fdControl.closedFDs == [9_999])
        #expect(fdControl.cloexecCalls == ["\(master)=true"])
        let kept = try #require(b.supervisor.sessionInfos.first)
        #expect(b.supervisor.sessionInfos.count == 1)
        #expect(kept.pid == 700)
        #expect(kept.state == .running)
        #expect(kept.cols == 132)
        #expect(kept.rows == 43)
        #expect(kept.clientMetadata == nil)

        let client = try #require(await b.connectedClient())
        client.send(.attach(sessionID: kept.id))
        #expect(await client.next(where: { if case .attached = $0 { true } else { false } }) != nil)
        client.send(.input(sessionID: kept.id, Data("echo hi\n".utf8)))
        #expect(await FakeShellReader.read(fd: shellEnd, until: "echo hi")?.contains("echo hi") == true)
        b.scheduler.advance(by: 3600)
        b.supervisor.sync {}
        #expect(b.signals.sent.isEmpty)
        client.close()
    }

    @Test func aMasterListedTwiceStaysOpenForTheShellThatIsKept() {
        let (master, shellEnd) = Self.socketPair()
        defer { close(shellEnd) }
        let b = SupervisorHarness()
        let fdControl = RecordingFDControl()
        fdControl.children = [700, 701]
        let result = b.supervisor.sync {
            b.supervisor.salvage([.init(pid: 700, masterFD: master), .init(pid: 700, masterFD: master), .init(pid: 701, masterFD: master)], fdControl: fdControl)
        }
        #expect(result == .init(kept: 1, ended: 1))
        #expect(fdControl.closedFDs.isEmpty)
        #expect(b.supervisor.sessionInfos.filter { $0.state == .running }.map(\.pid) == [700])
        #expect(b.signals.signals(to: 701) == [SIGHUP])
    }

    @Test func salvageWithoutAListEndsEveryChild() async {
        let b = SupervisorHarness()
        let fdControl = RecordingFDControl()
        fdControl.children = [700, 701]
        var warned: [Int] = []
        let result = b.supervisor.sync {
            b.supervisor.salvage(nil, fdControl: fdControl) { count in
                #expect(b.signals.sent.isEmpty, "the record comes first")
                warned.append(count)
            }
        }
        #expect(result == .init(kept: 0, ended: 2))
        #expect(warned == [2])
        #expect(b.signals.signals(to: 700) == [SIGHUP])
        #expect(b.signals.signals(to: 701) == [SIGHUP])
    }

    @Test func aDamagedHandoffFileIsNoticedBeforeTheSwitch() throws {
        let state = Self.state([Self.session(pid: 801, masterFD: 7), Self.session(pid: 802, masterFD: -1, exitStatus: 0, unclaimed: Date())])
        let data = try HostHandoffEnvelope.encode(state, helperPID: 5)
        let fd = try #require(HostHandoffFile.write(data))
        defer { close(fd) }
        #expect(HostHandoffFile.holds(state, helperPID: 5, in: fd))
        // The next image still finds the whole file.
        #expect(HostHandoffFile.read(fd) == data)
        #expect(!HostHandoffFile.holds(state, helperPID: 6, in: fd))
        #expect(!HostHandoffFile.holds(Self.state([]), helperPID: 5, in: fd))
        var byte: UInt8 = 0xFF
        #expect(pwrite(fd, &byte, 1, off_t(data.count - 1)) == 1)
        #expect(!HostHandoffFile.holds(state, helperPID: 5, in: fd))
        #expect(ftruncate(fd, off_t(data.count / 2)) == 0)
        #expect(!HostHandoffFile.holds(state, helperPID: 5, in: fd))
    }

    @Test func salvageEndsAShellWithoutOne() async {
        let b = SupervisorHarness()
        let fdControl = RecordingFDControl()
        fdControl.children = [700, 701, 9999]
        fdControl.valid = false
        _ = b.supervisor.sync {
            b.supervisor.salvage([.init(pid: 700, masterFD: 20), .init(pid: 701, masterFD: 21), .init(pid: 702, masterFD: 22)], fdControl: fdControl)
        }
        #expect(Set(fdControl.closedFDs) == [20, 21, 22])
        b.scheduler.advance(by: 2)
        _ = await b.event { $0 == .signalled(pgid: 701, signal: SIGTERM) }
        b.scheduler.advance(by: 2)
        _ = await b.event { $0 == .signalled(pgid: 701, signal: SIGKILL) }
        for pid: pid_t in [700, 701] {
            b.signals.markGone(pid)
            b.watcher.exit(pid, status: 137)
        }
        _ = await b.event { if case .dropped = $0 { true } else { false } }
        _ = await b.event { if case .dropped = $0 { true } else { false } }
        #expect(b.signals.signals(to: 700) == [SIGHUP, SIGTERM, SIGKILL])
        #expect(b.signals.signals(to: 701) == [SIGHUP, SIGTERM, SIGKILL])
        #expect(b.signals.signals(to: 702).isEmpty)
        #expect(b.signals.signals(to: 9999).isEmpty)
        #expect(b.supervisor.sessionInfos.isEmpty)
    }

    @Test func exportRefusedWithAHelloClient() async {
        let a = SupervisorHarness()
        guard let client = await a.connectedClient() else { return }
        #expect(throws: HostSupervisor.HandoffError.clientConnected) { try a.supervisor.sync { try a.supervisor.exportHandoff() } }
        #expect(a.supervisor.sync { a.supervisor.handoffReadiness() } == .init(helloClients: true, isEmpty: true))
        client.close()
    }

    @Test func exportRefusedWhileShuttingDown() async {
        let a = SupervisorHarness()
        guard let client = await a.connectedClient(), await a.create(on: client) != nil else { return }
        client.send(.shutdown)
        _ = await a.event { if case .signalled = $0 { true } else { false } }
        client.close()
        _ = await a.event { $0 == .clientClosed }
        #expect(throws: HostSupervisor.HandoffError.shuttingDown) { try a.supervisor.sync { try a.supervisor.exportHandoff() } }
    }

    @Test func exportKeepsOnlyLiveMastersAcrossExec() {
        let fdControl = RecordingFDControl()
        fdControl.fds = [0, 1, 2, 5, 6, 7, 9, 11]
        HostExecPreparation.prepare(keeping: [7, 9, 11], fdControl: fdControl)
        #expect(Set(fdControl.cloexecCalls) == ["5=true", "6=true", "7=false", "9=false", "11=false"])
        #expect(fdControl.cloexecCalls.count == 5)
    }

    @Test func execFailureRestoresCloseOnExec() {
        let fdControl = RecordingFDControl()
        HostExecPreparation.rollback(masters: [7, 9], handoffFD: 11, fdControl: fdControl)
        #expect(fdControl.cloexecCalls == ["7=true", "9=true"])
        #expect(fdControl.closedFDs == [11])
    }

    @Test func censusClosesOnlyUnexpectedDescriptors() {
        let fdControl = RecordingFDControl()
        fdControl.fds = [0, 1, 2, 4, 7, 9]
        #expect(HostExecPreparation.closeUnexpected(keeping: [7, 9], fdControl: fdControl) == [4])
        #expect(fdControl.closedFDs == [4])
    }
}
