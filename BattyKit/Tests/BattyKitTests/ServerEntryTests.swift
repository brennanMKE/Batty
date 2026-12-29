// ServerEntryTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattyServe

final class FakePortScanner: PortListenerScanning, @unchecked Sendable {
    var listeners: [pid_t] = []
    /// The only listener, for tests that need no more than one.
    var listener: pid_t? {
        get { listeners.first }
        set { listeners = newValue.map { [$0] } ?? [] }
    }
    var scans = 0
    /// Holds `listeners(port:)` open, so a test can act while the caller is
    /// suspended in it.
    var gate: AsyncGate?

    func listeners(port: UInt16) async -> [pid_t] {
        scans += 1
        if let gate { await gate.enterAndWait() }
        return listeners
    }

    func isListening(pid: pid_t, port: UInt16) async -> Bool {
        scans += 1
        return listeners.contains(pid)
    }

    /// What `listeningPorts(of:)` finds, by pid.
    var ports: [pid_t: [UInt16]] = [:]

    func listeningPorts(of pids: [pid_t]) async -> Set<UInt16> {
        Set(pids.flatMap { ports[$0] ?? [] })
    }
}

/// A process table for Stop decisions. Pids sit above macOS's highest pid
/// (99998), so the stopper's own checks against Batty's real ancestors never
/// match them.
final class FakeProcessTable: ProcessTableReading, @unchecked Sendable {
    static let batty: pid_t = 100_100
    static let login: pid_t = 100_200
    static let shell: pid_t = 100_600
    static let jobLeader: pid_t = 100_700
    static let listener: pid_t = 100_900

    var selfPid: pid_t = FakeProcessTable.batty
    var records: [pid_t: ProcessRecord] = [:]
    var environments: [pid_t: [String]] = [:]
    var arguments: [pid_t: [String]] = [:]

    /// launchd, Batty's parent, Batty, `login`, the Tab's shell, and a
    /// `go run .` job (leader plus compiled listener) in its own group.
    init(tabID: UUID) {
        add(ProcessRecord(pid: 1, ppid: 0, pgid: 1, uid: 0))
        add(ProcessRecord(pid: 100_050, ppid: 1, pgid: 100_050))
        add(ProcessRecord(pid: Self.batty, ppid: 100_050, pgid: 100_050))
        add(ProcessRecord(pid: Self.login, ppid: Self.batty, pgid: Self.login, uid: 0))
        add(ProcessRecord(pid: Self.shell, ppid: Self.login, pgid: Self.shell, tpgid: Self.jobLeader))
        environments[Self.shell] = ["HOME=/tmp", ServerJobResolver.tabEnvironmentEntry(tabID)]
        startServerJob()
    }

    /// The `go run .` job, in front, as at first or after a Restart typed it
    /// again.
    func startServerJob(startSeconds: UInt64 = 10) {
        add(ProcessRecord(pid: Self.jobLeader, ppid: Self.shell, pgid: Self.jobLeader, startSeconds: startSeconds))
        add(ProcessRecord(pid: Self.listener, ppid: Self.jobLeader, pgid: Self.jobLeader, startSeconds: startSeconds + 1))
        setForeground(Self.jobLeader)
    }

    func add(_ record: ProcessRecord) {
        records[record.pid] = record
    }

    /// Puts group `pgid` in front in the Tab's terminal.
    func setForeground(_ pgid: pid_t) {
        records[Self.shell]?.tpgid = pgid
    }

    /// Removes group `pgid`; the shell is in front again if it was.
    func endJob(_ pgid: pid_t) {
        records = records.filter { $0.value.pgid != pgid }
        if records[Self.shell]?.tpgid == pgid { setForeground(Self.shell) }
    }

    /// A job of the Tab's shell, in front, with one process.
    func startJob(_ pid: pid_t, name: String = "", startSeconds: UInt64 = 20) {
        add(ProcessRecord(pid: pid, ppid: Self.shell, pgid: pid, startSeconds: startSeconds, name: name))
        setForeground(pid)
    }

    /// As when `sysctl` fails: a snapshot without processes.
    var snapshotFails = false
    private(set) var snapshotReads = 0
    private(set) var recordReads: [pid_t] = []

    func snapshot() -> ProcessSnapshot {
        snapshotReads += 1
        return ProcessSnapshot(snapshotFails ? [] : Array(records.values))
    }
    func record(of pid: pid_t) -> ProcessRecord? {
        recordReads.append(pid)
        return records[pid]
    }
    func environment(of pid: pid_t) -> [String]? { environments[pid] }
    func arguments(of pid: pid_t) -> [String]? { arguments[pid] }

    /// A PTY host whose children are Tab shells too (#0696).
    var hostPid: pid_t?
    var shellParentPids: Set<pid_t> { hostPid.map { [selfPid, $0] } ?? [selfPid] }
}

final class FakeHTTPProbe: HTTPProbing, @unchecked Sendable {
    var result: ProbeResult = .noResponse("refused")
    /// Answers for single URLs, before `result`.
    var results: [String: ProbeResult] = [:]
    var probes = 0

    func probe(_ url: URL) async -> ProbeResult {
        probes += 1
        return results[url.absoluteString] ?? result
    }
}

@MainActor
final class FakeServerTerminalSink: ServerTerminalSink {
    var armed: [String] = []
    private(set) var deliveries: [FakeCommandDelivery] = []
    /// What `runLine` answers.
    var takesInput = true
    var onRun: ((String) -> Void)?
    var ran: [String] = []
    var observers: [UUID: (Int?) -> Void] = [:]
    var shellExited = false
    var reportedShellPID: pid_t?

    var foregroundPID: pid_t?

    func armStartupCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) -> ServerCommandDelivery? {
        armed.append(line)
        let delivery = FakeCommandDelivery(line: line, events: events)
        deliveries.append(delivery)
        return delivery
    }
    /// The lines that reached the shell from `armStartupCommand`.
    var typed: [String] { deliveries.filter(\.isTyped).map(\.line) }
    func fireWillType() { for delivery in deliveries { delivery.type() } }
    func runLine(_ line: String) -> Bool {
        guard takesInput else { return false }
        ran.append(line)
        onRun?(line)
        return true
    }
    func addCommandFinishedObserver(_ observer: @escaping (Int?) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }
    func removeCommandFinishedObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    func finish(_ code: Int?) { for observer in Array(observers.values) { observer(code) } }
}

@MainActor
final class FakeCommandDelivery: ServerCommandDelivery {
    let line: String
    private(set) var isTyped = false
    private(set) var isCancelled = false
    private let events: (StartupCommandDeliveryEvent) -> Void

    init(line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
        self.line = line
        self.events = events
    }

    func type() {
        guard !isTyped, !isCancelled else { return }
        isTyped = true
        events(.willType)
    }

    func dismiss() {
        guard !isTyped, !isCancelled else { return }
        isCancelled = true
        events(.abandoned)
    }

    func cancel() -> Bool {
        guard !isTyped else { return false }
        dismiss()
        return true
    }
}

@MainActor
final class InAppTestBackend: ServerBackend {
    var kind: ServerBackendKind { .inApp }
    var canRestart: Bool { false }
    var canStop: Bool { true }
    var stopsOnTearDown: Bool { true }
    var command: String? { nil }
    var workingDirectory: String? { nil }
    var isAvailable: Bool { true }
    func start(events: @escaping (ServerBackendEvent) -> Void) {}
    func rerun() -> Bool { false }
    func detach() {}
    func stopDecision(listenerPid: pid_t?, table: ProcessTableReading) -> ServerStopDecision {
        guard let listenerPid else { return .nothing }
        return ServerJobResolver.planTreeStop(listener: listenerPid, snapshot: table.snapshot(), selfPid: table.selfPid)
    }
}

@MainActor
struct ServerEntryTests {
    let clock = TestClock()
    let scanner = FakePortScanner()
    let probe = FakeHTTPProbe()
    let signaller = FakeProcessSignaller(diesOn: [SIGINT])
    let sink = FakeServerTerminalSink()
    let tabID: UUID
    let table: FakeProcessTable

    init() {
        let id = UUID()
        tabID = id
        table = FakeProcessTable(tabID: id)
        signaller.table = table
    }

    func terminalBackend(command: String = "go run .", sink: FakeServerTerminalSink? = nil, present: @escaping () -> Bool = { true }, spawnBaseline: ShellSpawnBaseline? = nil) -> TerminalTabServerBackend {
        let target = sink ?? self.sink
        return TerminalTabServerBackend(tabID: tabID, command: command, workingDirectory: "/tmp/site", spawnBaseline: spawnBaseline, lookup: { _ in present() ? target : nil })
    }

    func content(backend: ServerBackend? = nil) -> ServerEntry {
        ServerEntry(
            port: 8083, backend: backend ?? terminalBackend(), clock: clock, scanner: scanner,
            probe: probe, commandLineProvider: { _ in "python3 -m http.server" },
            signaller: signaller, processTable: table, opener: { _ in }
        )
    }

    /// Starts the tick loop and waits until it sleeps; further ticks are
    /// driven with `performTick()`.
    func active(_ content: ServerEntry) async {
        content.setUp(visible: true)
        await clock.waitForSleepers(1)
    }

    @Test func startTypesTheCommandOnceTheShellIsReady() async {
        let content = content()
        content.setUp(visible: false)
        #expect(sink.armed == ["go run ."])
        #expect(sink.ran.isEmpty)
        #expect(content.state == .starting)
    }

    @Test func startingBecomesListeningWhenTheScannerFindsAListener() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(await content.waitForState { $0 == .listening(pid: FakeProcessTable.listener) } == .listening(pid: FakeProcessTable.listener))
        #expect(content.listenerPid == FakeProcessTable.listener)
    }

    @Test func listeningRecordsHTTPStatusFromTheProbe() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        probe.result = .answered(status: 200)
        await content.performTick()
        #expect(content.httpStatus == 200)
        #expect(content.isResponding == true)
    }

    @Test func listenerOwnedByAnotherUserShowsListeningWithoutPid() async {
        let content = content()
        await active(content)
        sink.fireWillType()
        probe.result = .answered(status: 301)
        await content.performTick()
        #expect(content.state == .listening(pid: nil))
    }

    @Test func commandFinishedWithoutStopIsCrashedWithExitCode() {
        let content = content()
        content.setUp(visible: false)
        sink.finish(1)
        #expect(content.state == .crashed(exitCode: 1))
        #expect(content.lastExitCode == 1)
    }

    @Test func exitZeroWithoutStopIsExitedNotCrashed() {
        let content = content()
        content.setUp(visible: false)
        sink.finish(0)
        #expect(content.state == .crashed(exitCode: 0))
        #expect(ServerEntryDisplay.stateText(content.state, isResponding: nil, kind: .terminal) == "Exited (0)")
    }

    @Test func stopSignalsTheJobGroupNotTheShell() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(FakeProcessTable.jobLeader))
        #expect(signaller.signals == [SIGINT])
    }

    @Test func stopThenCommandFinishedIsStoppedRequested() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        signaller.diesOn = []
        content.stop()
        _ = await content.waitForState { $0 == .stopping }
        table.endJob(FakeProcessTable.jobLeader)
        sink.finish(130)
        await clock.waitForSleepers(1)
        await clock.advance(by: .milliseconds(250))
        await content.awaitPendingWork()
        #expect(content.state == .stopped(exitCode: 130, reason: .requested))
        #expect(signaller.signals == [SIGINT])
        #expect(content.stopSignal == SIGINT)
    }

    @Test func stopRecordsTheSignalThatEndedTheProcess() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        signaller.diesOn = [SIGTERM]
        content.stop()
        await drive(Task { await content.awaitPendingWork() }, clock: clock)
        #expect(signaller.signals == [SIGINT, SIGTERM])
        #expect(content.stopSignal == SIGTERM)
    }

    @Test func restartStopsThenRetypesTheSameCommandInTheSameTab() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        await content.performRestart()
        #expect(signaller.signals == [SIGINT])
        #expect(sink.ran == ["go run ."])
        #expect(content.state == .starting)
    }

    @Test func terminalTabGoneShowsStoppedTerminalClosed() async {
        var present = true
        let content = content(backend: terminalBackend(present: { present }))
        await active(content)
        present = false
        await content.performTick()
        #expect(content.state == .stopped(exitCode: nil, reason: .terminalClosed))
    }

    @Test func tearDownCancelsTicksAndRemovesTheTabObserverSynchronously() async {
        let content = content()
        await active(content)
        #expect(sink.observers.count == 1)
        content.tearDown()
        #expect(sink.observers.isEmpty)
        #expect(content.lifecyclePhase == .tornDown)
    }

    @Test func tearDownDoesNotStopATerminalBackedServer() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        content.tearDown()
        #expect(signaller.sent.isEmpty)
    }

    @Test func tearDownStopsABackendThatStopsOnTearDown() async {
        let content = content(backend: InAppTestBackend())
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        content.tearDown()
        await content.awaitPendingWork()
        #expect(signaller.sent.first?.0 == .processTree(FakeProcessTable.listener))
    }

    @Test func aSharedServerCanNeitherStopNorRestart() async {
        let content = content(backend: ExternalProcessServerBackend())
        content.makeTerminalBackend = { _, _ in nil }
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.state == .listening(pid: FakeProcessTable.listener))
        #expect(!content.canStop)
        #expect(!content.canRestart)
        #expect(content.stopRefusal == nil)
    }

    @Test func aSharedServerStopSendsNoSignal() async {
        let content = content(backend: ExternalProcessServerBackend())
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        content.stop()
        content.restart()
        await content.awaitPendingWork()
        await content.performRestart()
        #expect(signaller.sent.isEmpty)
        #expect(content.state == .listening(pid: FakeProcessTable.listener))
    }

    /// Another Tab's agent already serves the port, in a group under its own
    /// shell: it is never this server, and never signalled.
    @Test func aListenerOfAnotherTabThatWasThereFirstNeitherCountsNorIsSignalled() async {
        let content = content()
        table.add(ProcessRecord(pid: 100_250, ppid: FakeProcessTable.batty, pgid: 100_250, uid: 0))
        table.add(ProcessRecord(pid: 100_650, ppid: 100_250, pgid: 100_650))
        table.environments[100_650] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        table.add(ProcessRecord(pid: 100_750, ppid: 100_650, pgid: 100_750))
        table.add(ProcessRecord(pid: 100_950, ppid: 100_750, pgid: 100_750))
        await active(content)
        scanner.listener = 100_950
        await content.performTick()
        #expect(content.state == .starting)
        #expect(content.listenerPid == nil)
        #expect(content.portHolder?.pid == 100_950)
        sink.fireWillType()
        await content.performTick()
        #expect(content.state == .starting)
        #expect(await content.performStop())
        #expect(signaller.sent.allSatisfy { $0.0 == .processGroup(FakeProcessTable.jobLeader) })
        #expect(content.portHolder?.pid == 100_950)
    }

    @Test func aListenerOfAnotherAppThatWasThereFirstNeitherCountsNorIsSignalled() async {
        let content = content()
        table.add(ProcessRecord(pid: 100_960, ppid: 1, pgid: 100_960))
        await active(content)
        scanner.listener = 100_960
        await content.performTick()
        #expect(content.state == .starting)
        #expect(content.portHolder?.pid == 100_960)
        #expect(await content.performStop())
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRefusesAListenerInTheShellsOwnGroup() async {
        let content = content()
        table.add(ProcessRecord(pid: 100_970, ppid: FakeProcessTable.shell, pgid: FakeProcessTable.shell))
        await active(content)
        scanner.listener = 100_970
        await content.performTick()
        #expect(content.stopRefusal != nil)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRefusesAJobGroupHoldingAProcessOutsideTheTab() async {
        let content = content()
        table.add(ProcessRecord(pid: 100_980, ppid: 1, pgid: FakeProcessTable.jobLeader))
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal != nil)
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRefusesWhenTheTabShellIsNotFound() async {
        let content = content()
        table.environments[FakeProcessTable.shell] = ["HOME=/tmp"]
        await active(content)
        sink.fireWillType()
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal != nil)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func pidReusedDuringEscalationIsNotSignalled() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        signaller.diesOn = []
        let stop = Task { await content.performStop() }
        // The tick loop's sleeper plus the stopper's first wait after SIGINT.
        await clock.waitForSleepers(2)
        let reused = ProcessRecord(pid: FakeProcessTable.jobLeader, ppid: FakeProcessTable.shell, pgid: FakeProcessTable.jobLeader, startSeconds: 99)
        table.add(reused)
        // The refusal itself may be cleared by a tick that runs while the
        // clock is driven, since the reused pid is a new job of the same Tab.
        #expect(await drive(stop, clock: clock) == false)
        #expect(signaller.signals == [SIGINT])
        #expect(content.state == .listening(pid: FakeProcessTable.listener))
    }

    /// The Tab's shell hides its environment, so it is found by start time
    /// after a baseline; a tick with a listener caches it.
    func cachedHiddenShellContent() async -> ServerEntry {
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        let content = content(backend: terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0)))
        scanner.listener = FakeProcessTable.listener
        await active(content)
        sink.fireWillType()
        await content.performTick()
        #expect(content.stopRefusal == nil)
        return content
    }

    /// A newer Tab whose hidden-environment shell started after the baseline
    /// and whose job group listens on the Pane's port.
    func addNewerTabServingThePort() {
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 60))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 60))
        table.environments[100_610] = []
        table.add(ProcessRecord(pid: 100_710, ppid: 100_610, pgid: 100_710, startSeconds: 61))
        table.add(ProcessRecord(pid: 100_910, ppid: 100_710, pgid: 100_710, startSeconds: 62))
        scanner.listener = 100_910
    }

    @Test func stopRefusesAfterTheTabShellExitsEvenWhenANewerShellHoldsThePort() async {
        let content = await cachedHiddenShellContent()
        for pid in [FakeProcessTable.shell, FakeProcessTable.jobLeader, FakeProcessTable.listener] {
            table.records.removeValue(forKey: pid)
        }
        addNewerTabServingThePort()
        await content.performTick()
        #expect(content.listenerPid == nil)
        #expect(await content.performStop() == false)
        #expect(content.lastOperationError?.contains("exited") == true)
        await content.performRestart()
        #expect(sink.ran.isEmpty)
        #expect(signaller.sent.isEmpty)
    }

    @Test func zombieTabShellRefusesStopWithoutRelookup() async {
        let content = await cachedHiddenShellContent()
        table.add(ProcessRecord(pid: FakeProcessTable.shell, ppid: FakeProcessTable.login, pgid: FakeProcessTable.shell, isZombie: true))
        addNewerTabServingThePort()
        await content.performTick()
        #expect(content.listenerPid == nil)
        #expect(await content.performStop() == false)
        #expect(content.lastOperationError?.contains("exited") == true)
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRetriesTheLookupWhileNoShellHasBeenFound() async {
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 51))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 51))
        let content = content(backend: terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0)))
        await active(content)
        sink.fireWillType()
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
        table.records.removeValue(forKey: 100_210)
        table.records.removeValue(forKey: 100_610)
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(FakeProcessTable.jobLeader))
    }

    /// The Tab's hidden-environment shell, started after a baseline of 40 s.
    func hideShellStartedAfterBaseline() -> TerminalTabServerBackend {
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        return terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0))
    }

    func addNewerHiddenShell() {
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 60))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 60))
        table.environments[100_610] = []
    }

    @Test func shellReadyPinsTheTabShellBeforeANewerTabStarts() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        await active(content)
        sink.fireWillType()
        addNewerHiddenShell()
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    @Test func shellReadyWithTwoFreshShellsPinsNothing() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        addNewerHiddenShell()
        await active(content)
        sink.fireWillType()
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func aServeListenerCarryingTheTabIDIsStoppableAfterANewerTabStarted() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        addNewerHiddenShell()
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        scanner.listener = FakeProcessTable.listener
        await active(content)
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(FakeProcessTable.jobLeader))
        #expect(signaller.sent.allSatisfy { $0.0 == .processGroup(FakeProcessTable.jobLeader) })
    }

    @Test func aNewerTabsListenerIsNeverSignalledThroughListenerEvidence() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        await active(content)
        addNewerTabServingThePort()
        table.environments[100_910] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        sink.fireWillType()
        await content.performTick()
        #expect(content.stopRefusal != nil)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func aShellOlderThanTheBaselineIsNeverCachedFromTheOnlyFreshShell() async {
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 30))
        addNewerHiddenShell()
        let content = content(backend: terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0)))
        await active(content)
        sink.fireWillType()
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
    }

    @Test func aPinnedShellTheListenerDoesNotDescendFromIsNeverCached() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        await active(content)
        sink.fireWillType()
        addNewerTabServingThePort()
        await content.performTick()
        #expect(content.stopRefusal != nil)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.map(\.0).allSatisfy { $0 == .processGroup(FakeProcessTable.jobLeader) })
        #expect(signaller.sent.isEmpty == false)
    }

    /// The Tab's own hidden-environment shell exits before anything cached
    /// it, and a newer Tab's job takes the port.
    func ownShellExitedAndNewerTabServesThePort() {
        for pid in [FakeProcessTable.shell, FakeProcessTable.jobLeader, FakeProcessTable.listener] {
            table.records.removeValue(forKey: pid)
        }
        addNewerTabServingThePort()
        let snapshot = table.snapshot()
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: ShellSpawnBaseline(seconds: 40, microseconds: 0), listener: 100_910, snapshot: snapshot, table: table)?.pid == 100_610)
        sink.shellExited = true
    }

    @Test func stopRefusesWhenTheTabShellExitedBeforeItWasConfirmed() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        await active(content)
        ownShellExitedAndNewerTabServesThePort()
        sink.fireWillType()
        await content.performTick()
        #expect(content.listenerPid == nil)
        #expect(await content.performStop() == false)
        #expect(content.lastOperationError?.contains("exited") == true)
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRefusesWhenAPinnedTabShellExitedBeforeAListenerConfirmedIt() async {
        let content = content(backend: hideShellStartedAfterBaseline())
        await active(content)
        sink.fireWillType()
        ownShellExitedAndNewerTabServesThePort()
        await content.performTick()
        #expect(content.listenerPid == nil)
        #expect(await content.performStop() == false)
        #expect(content.lastOperationError?.contains("exited") == true)
        #expect(signaller.sent.isEmpty)
    }

    @Test func stopRefusesOnceTheServersTabIsGone() async {
        var present = true
        let content = content(backend: terminalBackend(present: { present }))
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(content.stopRefusal == nil)
        present = false
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func aLiveTabShellIsStillStoppable() async {
        let content = content()
        await active(content)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(sink.shellExited == false)
        #expect(content.stopRefusal == nil)
        await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(FakeProcessTable.jobLeader))
    }

    /// BattyHost (100_300) with two hidden-environment shells started after
    /// a 40 s baseline: the Tab's own `100_620`, serving through `100_720` /
    /// `100_920`, and a newer Tab's `100_630`.
    func hostShellsStartedAfterBaseline(includeNewer: Bool = true) -> TerminalTabServerBackend {
        table.environments[FakeProcessTable.shell] = []
        table.hostPid = 100_300
        table.add(ProcessRecord(pid: 100_300, ppid: 1, pgid: 100_300))
        table.add(ProcessRecord(pid: 100_620, ppid: 100_300, pgid: 100_620, startSeconds: 50))
        table.environments[100_620] = []
        table.add(ProcessRecord(pid: 100_720, ppid: 100_620, pgid: 100_720, startSeconds: 51))
        table.add(ProcessRecord(pid: 100_920, ppid: 100_720, pgid: 100_720, startSeconds: 52))
        if includeNewer { addNewerHostShell() }
        return terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0))
    }

    func addNewerHostShell() {
        table.add(ProcessRecord(pid: 100_630, ppid: 100_300, pgid: 100_630, startSeconds: 60))
        table.environments[100_630] = []
    }

    func heuristicShell(listener: pid_t, reported: pid_t? = nil) -> pid_t? {
        ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: ShellSpawnBaseline(seconds: 40, microseconds: 0), listener: listener, snapshot: table.snapshot(), table: table, reportedShellPID: reported)?.pid
    }

    @Test func reportedShellPidStopsTheJobWhenTwoFreshHostShellsExist() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        #expect(heuristicShell(listener: 100_920) == nil)
        sink.reportedShellPID = 100_620
        scanner.listener = 100_920
        await active(content)
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.isEmpty == false)
        #expect(signaller.sent.allSatisfy { $0.0 == .processGroup(100_720) })
    }

    @Test func withoutAReportedShellPidTwoFreshHostShellsAreAmbiguous() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        await active(content)
        sink.fireWillType()
        scanner.listener = 100_920
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
        #expect(await content.performStop() == false)
        #expect(signaller.sent.isEmpty)
    }

    @Test func aShellPidReportedAfterShellReadyIsReadAtStop() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        await active(content)
        sink.fireWillType()
        scanner.listener = 100_920
        await content.performTick()
        #expect(content.stopRefusal?.contains("not found") == true)
        sink.reportedShellPID = 100_620
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(100_720))
    }

    @Test func shellReadyPinsTheReportedShell() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        await active(content)
        sink.reportedShellPID = 100_620
        sink.fireWillType()
        sink.reportedShellPID = nil
        scanner.listener = 100_920
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(100_720))
    }

    @Test func aReportedPidNoLongerUnderBattyHostFallsBackToTheHeuristic() async {
        let content = content(backend: hostShellsStartedAfterBaseline(includeNewer: false))
        table.add(ProcessRecord(pid: 100_640, ppid: 1, pgid: 100_640, startSeconds: 55))
        sink.reportedShellPID = 100_640
        scanner.listener = 100_920
        await active(content)
        await content.performTick()
        #expect(content.stopRefusal == nil)
        addNewerHostShell()
        let fresh = terminalBackend(spawnBaseline: ShellSpawnBaseline(seconds: 40, microseconds: 0))
        guard case .refused(let reason) = fresh.stopDecision(listenerPid: 100_920, table: table) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(reason.contains("not found"))
    }

    @Test func aReportedShellThatReplacedTheConfirmedShellRefusesStop() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        sink.reportedShellPID = 100_620
        scanner.listener = 100_920
        await active(content)
        sink.fireWillType()
        await content.performTick()
        #expect(content.stopRefusal == nil)
        table.add(ProcessRecord(pid: 100_730, ppid: 100_630, pgid: 100_730, startSeconds: 61))
        table.add(ProcessRecord(pid: 100_930, ppid: 100_730, pgid: 100_730, startSeconds: 62))
        #expect(heuristicShell(listener: 100_930, reported: 100_630) == 100_630)
        sink.reportedShellPID = 100_630
        scanner.listener = 100_930
        await content.performTick()
        #expect(content.listenerPid == nil)
        #expect(await content.performStop() == false)
        #expect(content.lastOperationError?.contains("exited") == true)
        #expect(signaller.sent.isEmpty)
    }

    @Test func aReportedPidMatchingTheConfirmedShellKeepsStopping() async {
        let content = content(backend: hostShellsStartedAfterBaseline())
        sink.reportedShellPID = 100_620
        scanner.listener = 100_920
        await active(content)
        await content.performTick()
        await content.performTick()
        #expect(content.stopRefusal == nil)
        _ = await content.performStop()
        #expect(signaller.sent.first?.0 == .processGroup(100_720))
    }

    @Test func tabRuntimeSinkReportsNoShellPidWithoutBattyHost() {
        #expect(TabRuntimeServerTerminalSink(tab: TabRuntime(hostBridgeFactory: .disabled)).reportedShellPID == nil)
        let factory = HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: FakeTransport())
        }
        let tab = TabRuntime(hostBridgeFactory: factory)
        #expect(tab.hostBridge != nil)
        #expect(TabRuntimeServerTerminalSink(tab: tab).reportedShellPID == nil)
    }

    @Test func tabRuntimeReportsShellExitedAfterTheTerminalCloses() {
        let tab = TabRuntime()
        let terminalSink = TabRuntimeServerTerminalSink(tab: tab)
        #expect(terminalSink.shellExited == false)
        tab.terminalDelegate.terminalDidClose(processAlive: false)
        #expect(terminalSink.shellExited == true)
    }

    @Test func listenerChangeFiresOnListenerChangeOncePerPid() async {
        let content = content(backend: ExternalProcessServerBackend())
        var seen: [pid_t] = []
        content.onListenerChange = { _, pid in seen.append(pid) }
        await active(content)
        await content.performTick()
        #expect(seen.isEmpty)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        await content.performTick()
        #expect(seen == [FakeProcessTable.listener])
        scanner.listener = 100_950
        await content.performTick()
        #expect(seen == [FakeProcessTable.listener, 100_950])
    }

    @Test func adoptListenerMovesStartingToListeningWithoutTheListenerCallback() async {
        let content = content(backend: ExternalProcessServerBackend())
        var seen: [pid_t] = []
        content.onListenerChange = { _, pid in seen.append(pid) }
        await active(content)
        #expect(content.state == .starting, "precondition")
        content.adoptListener(FakeProcessTable.listener)
        #expect(content.state == .listening(pid: FakeProcessTable.listener))
        #expect(content.listenerPid == FakeProcessTable.listener)
        #expect(seen.isEmpty)
    }

    @Test func firstTickAfterAdoptListenerDoesNotReportAListenerChange() async {
        let content = content(backend: ExternalProcessServerBackend())
        var seen: [pid_t] = []
        content.onListenerChange = { _, pid in seen.append(pid) }
        await active(content)
        content.adoptListener(FakeProcessTable.listener)
        scanner.listener = FakeProcessTable.listener
        await content.performTick()
        #expect(seen.isEmpty)
        #expect(content.state == .listening(pid: FakeProcessTable.listener))
    }

    @Test func tailnetAddressIsNilWhileNotShared() {
        #expect(ServerEntryDisplay.tailnetAddress(nil) == nil)
    }

    @Test func tailnetAddressIsTheTailnetURL() {
        #expect(ServerEntryDisplay.tailnetAddress(TailnetURL.make(dnsName: "host.tailnet.ts.net", port: 3000)) == "https://host.tailnet.ts.net:3000/")
    }

    @Test func tailnetAddressLeavesOutPort443() {
        #expect(ServerEntryDisplay.tailnetAddress(TailnetURL.make(dnsName: "host.tailnet.ts.net", port: 443)) == "https://host.tailnet.ts.net/")
    }

    @Test func tailnetMenuActionCoversShareStopAndAdopted() {
        #expect(ServerEntryDisplay.tailnetMenuAction(hasURL: false, adopted: false, offersSharing: true) == .share)
        #expect(ServerEntryDisplay.tailnetMenuAction(hasURL: false, adopted: false, offersSharing: false) == nil)
        #expect(ServerEntryDisplay.tailnetMenuAction(hasURL: true, adopted: false, offersSharing: true) == .stop)
        #expect(ServerEntryDisplay.tailnetMenuAction(hasURL: true, adopted: true, offersSharing: false) == .adoptedNote)
    }
}

struct ServerEntryDisplayReplyPathTests {
    @Test func replyPathDropsPrivateForSystemSymlinks() {
        #expect(ServerEntryDisplay.replyPath("/private/tmp") == "/tmp")
        #expect(ServerEntryDisplay.replyPath("/tmp") == "/tmp")
        #expect(ServerEntryDisplay.replyPath(nil) == nil)
        let missing = "/private/nonexistent-\(UUID().uuidString)"
        #expect(ServerEntryDisplay.replyPath(missing) == missing)
    }
}
