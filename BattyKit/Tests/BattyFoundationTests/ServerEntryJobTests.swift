// ServerEntryJobTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

/// Stop and Restart of a server that runs without a listener on its port
/// (#1129).
@MainActor
struct ServerEntryJobTests {
    let clock = TestClock()
    let scanner = FakePortScanner()
    let probe = FakeHTTPProbe()
    let signaller = FakeProcessSignaller(diesOn: [SIGINT])
    let sink = FakeServerTerminalSink()
    let tabID: UUID
    let table: FakeProcessTable
    static let vim: pid_t = 100_640
    static let serve: pid_t = 100_800

    init() {
        let id = UUID()
        tabID = id
        table = FakeProcessTable(tabID: id)
        signaller.table = table
    }

    func entry(command: String = "npm run dev", baseline: ShellSpawnBaseline? = nil) async -> ServerEntry {
        let sink = sink
        let backend = TerminalTabServerBackend(tabID: tabID, command: command, workingDirectory: "/tmp", spawnBaseline: baseline, lookup: { _ in sink })
        let entry = ServerEntry(
            port: 5173, backend: backend, clock: clock, scanner: scanner, probe: probe,
            commandLineProvider: { _ in nil }, signaller: signaller, processTable: table, opener: { _ in }
        )
        entry.setUp(visible: true)
        await clock.waitForSleepers(1)
        return entry
    }

    /// An entry whose command was typed; its job is in front and nothing
    /// listens.
    func typed(command: String = "npm run dev", baseline: ShellSpawnBaseline? = nil) async -> ServerEntry {
        let entry = await entry(command: command, baseline: baseline)
        sink.fireWillType()
        await entry.performTick()
        return entry
    }

    func finish(_ operation: Task<String?, Never>) async -> String? {
        await drive(operation, clock: clock)
    }

    let stopped = ServerEntryState.stopped(exitCode: nil, reason: .requested)

    // MARK: - Stop

    @Test func stopWithoutAListenerSignalsTheForegroundJob() async {
        let entry = await typed()
        #expect(entry.state == .starting && entry.listenerPid == nil, "precondition")
        #expect(entry.canStop)
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
        #expect(entry.stopSignal == SIGINT)
        #expect(entry.state == stopped)
    }

    @Test func stopWithoutAListenerIsStoppedOnlyOnceTheShellIsInFront() async {
        let entry = await typed()
        table.setForeground(100_777) // a group with nothing left in it
        table.records.removeValue(forKey: FakeProcessTable.jobLeader)
        table.records.removeValue(forKey: FakeProcessTable.listener)
        let stop = entry.stop()
        #expect(await entry.waitForState { $0 == .stopping } == .stopping)
        await clock.waitForSleepers(2)
        #expect(entry.state == .stopping)
        table.setForeground(FakeProcessTable.shell)
        #expect(await finish(stop) == nil)
        #expect(entry.state == stopped)
    }

    @Test func stopWhenOnlyTheURLAnswersStopsTheJob() async {
        let entry = await typed()
        probe.result = .answered(status: 200)
        await entry.performTick()
        #expect(entry.state == .listening(pid: nil), "precondition")
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.signals == [SIGINT])
        #expect(entry.state == stopped)
    }

    @Test func stopBeforeTheCommandIsTypedCancelsItAndItIsNeverTyped() async {
        let entry = await entry()
        #expect(await finish(entry.stop()) == nil)
        sink.fireWillType()
        #expect(sink.typed.isEmpty)
        #expect(signaller.sent.isEmpty)
        #expect(entry.stopSignal == nil)
        #expect(entry.state == stopped)
    }

    @Test func stopInTheTurnBeforeTypingCancelsIt() async {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        let input = RecordingTerminalInputSink()
        let delivery = tab.armStartupCommand("npm run dev", sink: input)
        tab.terminalDelegate.terminalDidChangeWorkingDirectory("/work")
        #expect(!tab.terminalDelegate.hasPendingStartupCommandForTesting, "precondition: it waits only for its main turn")
        #expect(TabRuntimeCommandDelivery(tab: tab, delivery: delivery).cancel())
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(input.events.isEmpty)
    }

    @Test func cancellingAWaitingCommandDisarmsTheTab() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        let delivery = tab.armStartupCommand("npm run dev", sink: RecordingTerminalInputSink())
        #expect(tab.terminalDelegate.hasPendingStartupCommandForTesting, "precondition")
        #expect(TabRuntimeCommandDelivery(tab: tab, delivery: delivery).cancel())
        #expect(!tab.terminalDelegate.hasPendingStartupCommandForTesting)
    }

    @Test func stopRightAfterTypingWaitsForTheJob() async {
        table.endJob(FakeProcessTable.jobLeader)
        let entry = await entry()
        sink.fireWillType()
        let stop = entry.stop()
        #expect(await entry.waitForState { $0 == .stopping } == .stopping)
        await clock.waitForSleepers(2)
        #expect(signaller.sent.isEmpty)
        table.startJob(Self.serve)
        #expect(await finish(stop) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(Self.serve)])
    }

    @Test func stopWithNoJobAndAnIdleShellIsStoppedWithoutASignal() async {
        table.endJob(FakeProcessTable.jobLeader)
        let entry = await entry()
        sink.fireWillType()
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.isEmpty)
        #expect(entry.stopSignal == nil)
        #expect(entry.state == stopped)
    }

    @Test func stopFollowsTheNextCommandOfTheLine() async {
        let entry = await typed(command: "build; serve")
        signaller.onDeath = { [table] target in
            if target == .processGroup(FakeProcessTable.jobLeader) { table.startJob(Self.serve) }
        }
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader), .processGroup(Self.serve)])
        #expect(entry.state == stopped)
    }

    @Test func stopLooksAgainForACommandThatComesUpLate() async {
        let entry = await typed(command: "build; serve")
        let stop = entry.stop()
        #expect(await entry.waitForState { $0 == .stopping } == .stopping)
        await clock.waitForSleepers(2)
        #expect(signaller.signals == [SIGINT], "precondition: the first command is gone and the shell is in front")
        table.startJob(Self.serve)
        #expect(await finish(stop) == nil)
        #expect(signaller.sent.map(\.0).last == .processGroup(Self.serve))
    }

    @Test func stopGivesUpAfterThreeRoundsAndSaysWhatRuns() async {
        let entry = await typed(command: "while true; do serve; done")
        var next = Self.serve
        signaller.onDeath = { [table] _ in
            next += 1
            table.startJob(next, name: "node")
        }
        let error = await finish(entry.stop())
        #expect(error == "stop failed: node (pid \(next)) still runs in this server's terminal")
        #expect(signaller.sent.count == 3)
        #expect(entry.state.isRunning)
    }

    @Test func stopEndsAServerInItsOwnGroupAfterItsParentIsGone() async {
        let entry = await typed()
        table.add(ProcessRecord(pid: 100_850, ppid: FakeProcessTable.jobLeader, pgid: 100_850, startSeconds: 12))
        scanner.listener = 100_850
        await entry.performTick()
        #expect(entry.state == .listening(pid: 100_850), "precondition")
        signaller.onDeath = { [table] target in
            if target == .processGroup(FakeProcessTable.jobLeader) { table.records[100_850]?.ppid = 1 }
        }
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader), .processGroup(100_850)])
        #expect(entry.state == stopped)
    }

    /// The server's command ended, its shell doesn't report that, and the
    /// user opened an editor in the same terminal.
    func editorAfterTheCommand() async -> ServerEntry {
        let entry = await typed()
        table.endJob(FakeProcessTable.jobLeader)
        await entry.performTick()
        await entry.performTick()
        table.startJob(Self.vim, name: "vim")
        return entry
    }

    @Test func stopNeverSignalsAJobStartedByHand() async {
        let entry = await editorAfterTheCommand()
        #expect(await finish(entry.stop()) == "stop refused: vim (pid \(Self.vim)) runs in this server's terminal, and Batty didn't start it")
        #expect(signaller.sent.isEmpty)
        #expect(entry.state == .starting)
        #expect(entry.canStop)
    }

    @Test func aSuspendedServerIsStoppedAndTheProgramInFrontIsLeftAlone() async {
        let entry = await typed()
        table.setForeground(FakeProcessTable.shell) // Control-Z
        await entry.performTick()
        await entry.performTick()
        table.startJob(Self.vim, name: "vim")
        await entry.performTick()
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
        #expect(table.records[Self.vim] != nil)
    }

    @Test func aShellFunctionThatRunsCommandSubstitutionsIsNotOver() async {
        table.endJob(FakeProcessTable.jobLeader)
        let entry = await entry()
        sink.fireWillType()
        table.add(ProcessRecord(pid: 100_661, ppid: FakeProcessTable.shell, pgid: FakeProcessTable.shell, startSeconds: UInt64(Int32.max) * 4))
        for _ in 0..<4 { await entry.performTick() }
        table.records.removeValue(forKey: 100_661)
        table.startJob(Self.serve)
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(Self.serve)])
    }

    @Test func aHandStartedServerOnThePortIsStoppable() async {
        let entry = await editorAfterTheCommand()
        scanner.listener = Self.vim
        await entry.performTick()
        #expect(entry.state == .listening(pid: Self.vim), "precondition")
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(Self.vim)])
    }

    @Test func stopRefusesWithoutAListenerWhenTheShellIsUnknown() async {
        table.environments[FakeProcessTable.shell] = []
        let entry = await typed()
        let error = await finish(entry.stop())
        #expect(error?.hasPrefix("stop refused: ") == true && error?.contains("can't tell") == true)
        #expect(signaller.sent.isEmpty)
        #expect(entry.state == .starting)
        #expect(entry.canStop, "a refusal without a listener must not disable Stop")
    }

    @Test func aHintIsUsedOnlyWhenTheForegroundConfirmsIt() async {
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        let entry = await typed(baseline: ShellSpawnBaseline(seconds: 40, microseconds: 0))
        #expect(await finish(entry.stop()) != nil)
        sink.foregroundPID = Self.vim
        #expect(await finish(entry.stop()) != nil)
        #expect(signaller.sent.isEmpty)
        sink.foregroundPID = FakeProcessTable.jobLeader
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    @Test func aShellReplacedByTheServerIsRefused() async {
        table.records[FakeProcessTable.shell]?.name = "zsh"
        let entry = await typed(command: "exec node server.js")
        table.endJob(FakeProcessTable.jobLeader)
        table.records[FakeProcessTable.shell]?.name = "node"
        #expect(await finish(entry.stop())?.contains("node (pid \(FakeProcessTable.shell)) replaced the shell") == true)
        #expect(await finish(entry.restart()) != nil)
        #expect(signaller.sent.isEmpty && sink.ran.isEmpty)
    }

    /// `exec fish` in `.zshrc`: Batty can find the shell before that.
    @Test func aShellThatReplacedItselfBeforeItsPromptIsStillTheShell() async {
        table.records[FakeProcessTable.shell]?.name = "zsh"
        let entry = await entry()
        table.records[FakeProcessTable.shell]?.name = "fish"
        sink.fireWillType()
        await entry.performTick()
        #expect(await finish(entry.restart()) == nil)
        #expect(sink.ran == ["npm run dev"])
        #expect(await finish(entry.stop()) == nil)
        #expect(signaller.sent.first?.0 == .processGroup(FakeProcessTable.jobLeader))
    }

    @Test func aServerOfAnotherUserStaysListedAndIsNamed() async {
        table.records[FakeProcessTable.jobLeader]?.name = "caddy"
        let entry = await typed()
        signaller.failure = EPERM
        let expected = "stop failed: caddy (pid \(FakeProcessTable.jobLeader)) belongs to another user; press Control-C in its terminal"
        #expect(await finish(entry.stop()) == expected)
        #expect(entry.state == .starting)
        #expect(await finish(entry.restart()) == expected)
        #expect(sink.ran.isEmpty)
    }

    @Test func aDismissedCommandLeavesTheList() async throws {
        let entry = await entry()
        try #require(sink.deliveries.first).dismiss()
        #expect(entry.state == stopped)
    }

    // MARK: - Restart

    @Test func restartWithoutAListenerTypesOnlyAfterTheJobEnded() async {
        let entry = await typed()
        var events: [String] = []
        signaller.onDeath = { _ in events.append("ended") }
        sink.onRun = { events.append("typed \($0)") }
        #expect(await finish(entry.restart()) == nil)
        #expect(signaller.signals == [SIGINT])
        #expect(events == ["ended", "typed npm run dev"])
        #expect(entry.state == .starting)
    }

    @Test func restartTypesNothingWhenTheStopFails() async {
        let entry = await typed()
        signaller.diesOn = []
        signaller.survivesSIGKILL = true
        #expect(await finish(entry.restart()) == "stop failed: pid \(FakeProcessTable.jobLeader) is still running")
        #expect(sink.ran.isEmpty)
        #expect(entry.state == .starting)
    }

    @Test func restartTypesNothingWhileAnotherProgramIsInFront() async {
        let entry = await editorAfterTheCommand()
        #expect(await finish(entry.restart())?.contains("vim (pid \(Self.vim))") == true)
        #expect(sink.ran.isEmpty && signaller.sent.isEmpty)
    }

    /// The server runs suspended, with an editor in front: it can be
    /// stopped, but its command must not land in the editor.
    @Test func restartTypesNothingIntoAnEditorOverASuspendedServer() async {
        let entry = await typed()
        table.setForeground(FakeProcessTable.shell)
        await entry.performTick()
        await entry.performTick()
        table.startJob(Self.vim, name: "vim")
        #expect(await finish(entry.restart())?.hasPrefix("restart failed: ") == true)
        #expect(sink.ran.isEmpty)
        #expect(entry.state == stopped)
    }

    /// A prompt hook that runs a program of its own (`precmd`).
    @Test func restartWaitsForTheProgramsOfThePrompt() async {
        let entry = await typed()
        signaller.onDeath = { [table, sink] _ in
            sink.finish(130)
            table.startJob(Self.serve, name: "git")
        }
        let restart = entry.restart()
        #expect(await entry.waitForState { $0 == .stopped(exitCode: 130, reason: .requested) } == .stopped(exitCode: 130, reason: .requested))
        await clock.waitForSleepers(2)
        #expect(sink.ran.isEmpty)
        table.endJob(Self.serve)
        #expect(await finish(restart) == nil)
        #expect(sink.ran == ["npm run dev"])
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    /// A prompt that takes longer than any fixed wait for it.
    @Test func restartWaitsForASlowPrompt() async {
        let entry = await typed()
        signaller.onDeath = { [table, sink] _ in
            sink.finish(130)
            table.startJob(Self.serve, name: "git", startSeconds: .max)
        }
        let restart = entry.restart()
        for _ in 0..<40 {
            await clock.waitForSleepers(2)
            await clock.advance(by: .milliseconds(250))
        }
        await clock.waitForSleepers(2)
        #expect(sink.ran.isEmpty)
        table.endJob(Self.serve)
        #expect(await finish(restart) == nil)
        #expect(sink.ran == ["npm run dev"])
        #expect(signaller.sent.map(\.0) == [.processGroup(FakeProcessTable.jobLeader)])
    }

    /// A program of the prompt can have ended without the shell being back in
    /// front, just as Restart looks.
    @Test func restartDoesNotGiveUpBetweenTwoProgramsOfThePrompt() async throws {
        let entry = await typed()
        signaller.onDeath = { [table, sink] _ in
            sink.finish(130)
            table.startJob(Self.serve, name: "git", startSeconds: .max)
        }
        let restart = entry.restart()
        for step in 0..<20 {
            try #require(await clock.waitForSleepers(2), "Restart gave up on the prompt")
            table.records[Self.serve]?.isZombie = step >= 10
            await clock.advance(by: .milliseconds(250))
        }
        await clock.waitForSleepers(2)
        #expect(sink.ran.isEmpty)
        table.endJob(Self.serve)
        #expect(await finish(restart) == nil)
        #expect(sink.ran == ["npm run dev"])
    }

    @Test func restartGivesUpOnAPromptThatNeverComes() async {
        let entry = await typed()
        signaller.onDeath = { [table, sink] _ in
            sink.finish(130)
            table.startJob(Self.serve, name: "git", startSeconds: .max)
        }
        let restart = entry.restart()
        // 17 s; the `batty` command waits 20 s.
        for _ in 0..<68 {
            await clock.waitForSleepers(2)
            await clock.advance(by: .milliseconds(250))
        }
        #expect(await awaitBoundedValue { await restart.value } == "restart failed: the server stopped, but its terminal isn't at a prompt, so the command wasn't typed")
        #expect(sink.ran.isEmpty)
        #expect(entry.state == .stopped(exitCode: 130, reason: .requested))
    }

    @Test func restartBeforeTypingTypesTheCommandOnce() async {
        let entry = await entry()
        #expect(await finish(entry.restart(replacing: ServerLaunch(command: "npm run preview", workingDirectory: "/tmp"))) == nil)
        sink.fireWillType()
        #expect(sink.typed == ["npm run preview"])
        #expect(sink.ran.isEmpty && signaller.sent.isEmpty)
        #expect(entry.state == .starting)
    }

    @Test func restartReportsATerminalThatTookNoInput() async {
        let entry = await typed()
        sink.takesInput = false
        #expect(await finish(entry.restart()) == "restart failed: the server stopped, but its terminal didn't take the command")
        #expect(entry.state == stopped)
    }

    @Test func aStopDuringARestartWins() async {
        let entry = await typed()
        signaller.diesOn = []
        let restart = entry.restart()
        #expect(await entry.waitForState { $0 == .stopping } == .stopping)
        let stop = entry.stop()
        #expect(await finish(restart) == "restart failed: the server was stopped meanwhile")
        #expect(await finish(stop) == nil)
        #expect(sink.ran.isEmpty)
        #expect(entry.state == stopped)
    }

    @Test func aRestartDuringAStopRunsAfterIt() async {
        let entry = await typed()
        signaller.diesOn = [SIGTERM]
        let stop = entry.stop()
        #expect(await entry.waitForState { $0 == .stopping } == .stopping)
        let restart = entry.restart()
        #expect(await finish(stop) == nil)
        #expect(await finish(restart) == nil)
        #expect(sink.ran == ["npm run dev"])
        #expect(entry.state == .starting)
    }

    @Test func aRefusedReplacementKeepsTheOldCommand() async {
        let entry = await editorAfterTheCommand()
        #expect(await finish(entry.restart(replacing: ServerLaunch(command: "other", workingDirectory: "/other"))) != nil)
        #expect(entry.backend.command == "npm run dev")
        #expect(entry.backend.workingDirectory == "/tmp")
    }

    /// The shell reports an ended command from its next prompt, which can be
    /// after Batty typed the new one.
    @Test func theLateReportOfTheStoppedCommandDoesNotEndTheNewOne() async {
        let entry = await typed()
        #expect(await finish(entry.restart()) == nil)
        sink.finish(130)
        #expect(entry.state == .starting)
        sink.finish(1)
        #expect(entry.state == .crashed(exitCode: 1))
    }
}

@MainActor
struct ServerJobResolverForegroundTests {
    let tabID = UUID()

    private func shell(tpgid: pid_t) -> ProcessRecord {
        ProcessRecord(pid: FakeProcessTable.shell, ppid: FakeProcessTable.login, pgid: FakeProcessTable.shell, tpgid: tpgid)
    }

    private func plan(_ table: FakeProcessTable, group: pid_t) throws -> ServerStopDecision {
        let snapshot = table.snapshot()
        return ServerJobResolver.planGroupStop(group: group, shell: try #require(snapshot.records[FakeProcessTable.shell]), snapshot: snapshot, selfPid: table.selfPid)
    }

    @Test func theShellInFront() {
        #expect(ServerJobResolver.foreground(of: shell(tpgid: FakeProcessTable.shell)) == .shell)
    }

    @Test func aJobInFront() {
        #expect(ServerJobResolver.foreground(of: shell(tpgid: FakeProcessTable.jobLeader)) == .job(FakeProcessTable.jobLeader))
    }

    @Test func noTerminalIsUnknown() {
        #expect(ServerJobResolver.foreground(of: shell(tpgid: 0)) == .unknown)
        #expect(ServerJobResolver.foreground(of: shell(tpgid: -1)) == .unknown)
    }

    @Test func theShellsOwnGroupIsNeverPlanned() throws {
        guard case .refused = try plan(FakeProcessTable(tabID: tabID), group: FakeProcessTable.shell) else {
            Issue.record("the shell's own group was planned")
            return
        }
    }

    @Test func anOrphanOfThePlannedJobStaysStoppable() throws {
        let table = FakeProcessTable(tabID: tabID)
        guard case .signal(let plan) = try plan(table, group: FakeProcessTable.jobLeader) else { Issue.record("no plan"); return }
        table.records.removeValue(forKey: FakeProcessTable.jobLeader)
        table.records[FakeProcessTable.listener]?.ppid = 1
        #expect(ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) == .proceed)
    }

    @Test func aReusedPidIsRefused() throws {
        let table = FakeProcessTable(tabID: tabID)
        guard case .signal(let plan) = try plan(table, group: FakeProcessTable.jobLeader) else { Issue.record("no plan"); return }
        table.records.removeValue(forKey: FakeProcessTable.jobLeader)
        table.add(ProcessRecord(pid: FakeProcessTable.listener, ppid: 1, pgid: FakeProcessTable.jobLeader, startSeconds: 99))
        guard case .refuse = ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) else {
            Issue.record("a process with a reused pid was accepted")
            return
        }
    }
}
