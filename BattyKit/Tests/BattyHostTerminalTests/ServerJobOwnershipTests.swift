// ServerJobOwnershipTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyHostTestSupport

@MainActor
struct ServerJobOwnershipTests {
    let tabID = UUID()

    private func shell(_ table: FakeProcessTable) throws -> ProcessRecord {
        try #require(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table))
    }

    @Test func locatesTheTabShellUnderBattysLoginChild() throws {
        let table = FakeProcessTable(tabID: tabID)
        #expect(try shell(table).pid == FakeProcessTable.shell)
    }

    @Test func aNestedShellCarryingTheSameTabIDIsNotTheTabShell() throws {
        let table = FakeProcessTable(tabID: tabID)
        table.add(ProcessRecord(pid: 100_610, ppid: FakeProcessTable.shell, pgid: 100_610))
        table.environments[100_610] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        #expect(try shell(table).pid == FakeProcessTable.shell)
    }

    @Test func aProcessOutsideBattyCarryingTheTabIDIsNotTheTabShell() {
        let table = FakeProcessTable(tabID: UUID())
        table.add(ProcessRecord(pid: 100_620, ppid: 1, pgid: 100_620))
        table.environments[100_620] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aListenerInItsOwnGroupUnderTheShellIsStopped() throws {
        let table = FakeProcessTable(tabID: tabID)
        let decision = ServerJobResolver.planGroupStop(listener: FakeProcessTable.listener, shell: try shell(table), snapshot: table.snapshot(), selfPid: table.selfPid)
        guard case .signal(let plan) = decision else { Issue.record("expected a plan, got \(decision)"); return }
        #expect(plan.target == .processGroup(FakeProcessTable.jobLeader))
        #expect(plan.anchor?.pid == FakeProcessTable.jobLeader)
    }

    @Test func aListenerOutsideTheTabShellTreeIsRefused() throws {
        let table = FakeProcessTable(tabID: tabID)
        table.add(ProcessRecord(pid: 100_990, ppid: 1, pgid: 100_990))
        let decision = ServerJobResolver.planGroupStop(listener: 100_990, shell: try shell(table), snapshot: table.snapshot(), selfPid: table.selfPid)
        guard case .refused = decision else { Issue.record("expected a refusal, got \(decision)"); return }
    }

    @Test func battysOwnAndAncestorGroupsAreRefused() throws {
        let table = FakeProcessTable(tabID: tabID)
        let shellStamp = try shell(table).stamp
        for pgid: pid_t in [100_050, 1, 0] {
            let plan = StopPlan(target: .processGroup(pgid), shell: shellStamp, anchor: nil)
            guard case .refuse = ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) else {
                Issue.record("group \(pgid) was not refused")
                continue
            }
        }
    }

    @Test func battyAndAncestorTreesAreRefused() {
        let table = FakeProcessTable(tabID: tabID)
        for pid: pid_t in [FakeProcessTable.batty, 100_050, 1] {
            let decision = ServerJobResolver.planTreeStop(listener: pid, snapshot: table.snapshot(), selfPid: table.selfPid)
            guard case .refused = decision else { Issue.record("pid \(pid) was not refused, got \(decision)"); continue }
        }
    }

    @Test func aReusedTreeRootIsRefused() {
        let table = FakeProcessTable(tabID: tabID)
        let plan = StopPlan(target: .processTree(FakeProcessTable.listener), anchor: ProcessStamp(pid: FakeProcessTable.listener, startSeconds: 1, startMicroseconds: 0))
        guard case .refuse = ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) else {
            Issue.record("reused root was not refused")
            return
        }
    }

    @Test func anEmptiedGroupIsGone() throws {
        let table = FakeProcessTable(tabID: tabID)
        let plan = StopPlan(target: .processGroup(100_777), shell: try shell(table).stamp, anchor: nil)
        #expect(ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) == .gone)
    }

    @Test func environmentParsingStopsAtTheEndOfTheBlock() {
        var buffer: [UInt8] = []
        withUnsafeBytes(of: Int32(2)) { buffer.append(contentsOf: $0) }
        buffer += Array("/bin/zsh".utf8) + [0]
        while (buffer.count - 4) % 8 != 0 { buffer.append(0) }
        buffer += Array("-zsh".utf8) + [0] + Array("".utf8) + [0]
        buffer += Array("A=1".utf8) + [0] + Array("BATTY_TAB_ID=x".utf8) + [0] + [0] + Array("junk".utf8) + [0]
        #expect(SystemProcessTable.environment(fromProcArgs2: buffer) == ["A=1", "BATTY_TAB_ID=x"])
    }

    @Test func aShellWithAHiddenEnvironmentIsFoundAsTheOnlyShellStartedAfterTheBaseline() {
        let table = FakeProcessTable(tabID: tabID)
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 20))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 20))
        let baseline = ShellSpawnBaseline(seconds: 40, microseconds: 0)
        let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: baseline, snapshot: table.snapshot(), table: table)
        #expect(found?.pid == FakeProcessTable.shell)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func twoShellsStartedAfterTheBaselineAreAmbiguous() {
        let table = FakeProcessTable(tabID: tabID)
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 51))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 51))
        let baseline = ShellSpawnBaseline(seconds: 40, microseconds: 0)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: baseline, snapshot: table.snapshot(), table: table) == nil)
    }

    /// The Tab's hidden shell and a newer hidden shell, both started after
    /// the baseline.
    func twoFreshHiddenShells() -> FakeProcessTable {
        let table = FakeProcessTable(tabID: tabID)
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 50))
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 51))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 51))
        return table
    }

    let freshBaseline = ShellSpawnBaseline(seconds: 40, microseconds: 0)

    @Test func aHiddenShellIsFoundThroughTheListenersTabIDWhenTwoShellsStartedAfterTheBaseline() {
        let table = twoFreshHiddenShells()
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table)
        #expect(found?.pid == FakeProcessTable.shell)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aListenerNamingAnotherTabNeverPicksAShell() {
        let table = twoFreshHiddenShells()
        table.add(ProcessRecord(pid: 100_710, ppid: 100_610, pgid: 100_710, startSeconds: 61))
        table.add(ProcessRecord(pid: 100_910, ppid: 100_710, pgid: 100_710, startSeconds: 62))
        table.environments[100_910] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: 100_910, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aMixedTabIDChainIsAmbiguous() {
        let table = twoFreshHiddenShells()
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        table.environments[FakeProcessTable.jobLeader] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func listenerEvidenceStillRequiresAShellStartedAfterTheBaseline() {
        let table = twoFreshHiddenShells()
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 30))
        table.records.removeValue(forKey: 100_210)
        table.records.removeValue(forKey: 100_610)
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aListenerWithAHiddenEnvironmentFallsBackToTheOnlyFreshShellRule() {
        let table = twoFreshHiddenShells()
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table) == nil)
        table.records.removeValue(forKey: 100_210)
        table.records.removeValue(forKey: 100_610)
        let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table)
        #expect(found?.pid == FakeProcessTable.shell)
    }

    /// The Tab's own hidden shell started before the baseline, and another
    /// Tab's hidden shell after it.
    func staleOwnShellAndOneFreshShell() -> FakeProcessTable {
        let table = FakeProcessTable(tabID: tabID)
        table.environments[FakeProcessTable.shell] = []
        table.add(ProcessRecord(pid: FakeProcessTable.login, ppid: FakeProcessTable.batty, pgid: FakeProcessTable.login, uid: 0, startSeconds: 30))
        table.add(ProcessRecord(pid: 100_210, ppid: FakeProcessTable.batty, pgid: 100_210, uid: 0, startSeconds: 51))
        table.add(ProcessRecord(pid: 100_610, ppid: 100_210, pgid: 100_610, startSeconds: 51))
        return table
    }

    @Test func aListenerUnderAShellOlderThanTheBaselineNeverFallsBackToTheOnlyFreshShell() {
        let table = staleOwnShellAndOneFreshShell()
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table) == nil)
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(tabID)]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, snapshot: table.snapshot(), table: table) == nil)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, snapshot: table.snapshot(), table: table)?.pid == 100_610)
    }

    @Test func aListenerOutsideEveryTabShellNeverFallsBack() {
        let table = twoFreshHiddenShells()
        table.records.removeValue(forKey: 100_210)
        table.records.removeValue(forKey: 100_610)
        table.add(ProcessRecord(pid: 100_950, ppid: 1, pgid: 100_950, startSeconds: 60))
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: 100_950, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aListenerUnderAShellNamingAnotherTabNeverFallsBack() {
        let table = twoFreshHiddenShells()
        table.environments[100_610] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        table.add(ProcessRecord(pid: 100_710, ppid: 100_610, pgid: 100_710, startSeconds: 61))
        table.add(ProcessRecord(pid: 100_910, ppid: 100_710, pgid: 100_710, startSeconds: 62))
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, snapshot: table.snapshot(), table: table)?.pid == FakeProcessTable.shell)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: 100_910, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aTentativeShellIsAcceptedOnlyAsTheListenersNearestTabShell() throws {
        let table = twoFreshHiddenShells()
        let own = try #require(table.records[FakeProcessTable.shell]).stamp
        let other = try #require(table.records[100_610]).stamp
        let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, tentative: own, snapshot: table.snapshot(), table: table)
        #expect(found?.pid == FakeProcessTable.shell)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, tentative: other, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aTentativeShellIsRejectedWhenThePathNamesAnotherTab() throws {
        let table = twoFreshHiddenShells()
        let own = try #require(table.records[FakeProcessTable.shell]).stamp
        table.environments[FakeProcessTable.listener] = [ServerJobResolver.tabEnvironmentEntry(UUID())]
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, tentative: own, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aTentativeStampWithAnotherStartTimeIsNotAccepted() throws {
        let table = twoFreshHiddenShells()
        var stale = try #require(table.records[FakeProcessTable.shell]).stamp
        stale.startSeconds += 1
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: freshBaseline, listener: FakeProcessTable.listener, tentative: stale, snapshot: table.snapshot(), table: table) == nil)
    }

    @Test func aShellNamingAnotherTabIsNeverChosenByStartTime() {
        let table = FakeProcessTable(tabID: UUID())
        let baseline = ShellSpawnBaseline(seconds: 0, microseconds: 0)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: baseline, snapshot: table.snapshot(), table: table) == nil)
    }

    /// The real table reads a spawned child's parent, group and start time,
    /// and Batty's ancestry.
    @Test func systemTableRecordsASpawnedChild() async throws {
        let baseline = ShellSpawnBaseline.now()
        let child = try TestChildSpawner.spawnHeld("/bin/cat", arguments: ["/bin/cat"], ownGroup: false)
        let pid = child.pid
        let table = SystemProcessTable()
        let record = table.snapshot().records[pid]
        child.signal(SIGKILL)
        #expect(await child.reap() != nil)
        #expect(record?.ppid == getpid())
        #expect(record?.pgid == getpgrp())
        #expect(record.map(baseline.precedes) == true)
        #expect(table.snapshot().ancestors(of: getpid()).contains(getppid()))
    }

    // MARK: - #0696: shells parented by BattyHost

    private static let host: pid_t = 100_960
    private static let hostShell: pid_t = 100_965

    private func tableWithHostShell(environment: [String]) -> FakeProcessTable {
        let table = FakeProcessTable(tabID: UUID())
        table.hostPid = Self.host
        table.add(ProcessRecord(pid: Self.host, ppid: 1, pgid: Self.host))
        table.add(ProcessRecord(pid: Self.hostShell, ppid: Self.host, pgid: Self.hostShell))
        table.environments[Self.hostShell] = environment
        return table
    }

    @Test func locatesShellParentedByHelper() {
        let table = tableWithHostShell(environment: [ServerJobResolver.tabEnvironmentEntry(tabID)])
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table)?.pid == Self.hostShell)
    }

    @Test func reportedShellPidWinsOverEnvironmentScan() {
        // zsh hides its environment, so only the helper's report finds it.
        let table = tableWithHostShell(environment: [])
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table) == nil)
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table, reportedShellPID: Self.hostShell)?.pid == Self.hostShell)
    }

    @Test func reportedPidOutsideTheShellParentsIsIgnored() {
        let table = tableWithHostShell(environment: [])
        table.hostPid = nil
        #expect(ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: table.snapshot(), table: table, reportedShellPID: Self.hostShell) == nil)
    }

    /// After Batty gave up on a silent helper, or never reached it, no pid is
    /// recorded; its programs still run (#1122).
    @Test func aHelperWithoutAConnectionIsProtectedByItsName() {
        let table = tableWithHostShell(environment: [])
        table.records[Self.host]?.name = "BattyHost"
        let snapshot = table.snapshot()
        let tree = StopPlan(target: .processTree(Self.host), anchor: snapshot.records[Self.host]?.stamp)
        guard case .refuse = ServerJobResolver.check(tree, snapshot: snapshot, selfPid: table.selfPid) else {
            Issue.record("BattyHost must never be stopped")
            return
        }
        #expect(ServerJobResolver.protectedGroups(selfPid: table.selfPid, snapshot: snapshot).contains(snapshot.records[Self.host]?.pgid ?? 0))
    }

    /// libghostty starts a Tab's shell through `login`, which is setuid root.
    /// Taken for the user's own process, it passes for the Tab's shell, and
    /// the real shell for a job of it (#1129). Suspended, it does nothing.
    @Test func theLiveTableTakesLoginForRootsProcess() async throws {
        let login = try TestChildSpawner.spawn("/usr/bin/login", arguments: ["login"], ownGroup: true, suspended: true)
        let table = SystemProcessTable()
        let record = table.record(of: login.pid), listed = table.snapshot().records[login.pid]
        login.signal(SIGKILL)
        #expect(await login.reap() != nil)
        #expect(record?.name == "login" && record?.ppid == getpid())
        #expect(record?.uid == 0)
        #expect(listed?.uid == 0)
        #expect(table.record(of: getpid())?.uid == geteuid())
    }

    @Test func theLiveTableKnowsProcessNames() throws {
        let table = SystemProcessTable()
        let own = try #require(table.record(of: getpid()))
        #expect(!own.name.isEmpty)
        #expect(ProcessInfo.processInfo.processName.hasPrefix(own.name))
        #expect(table.snapshot().records[getpid()]?.name == own.name)
    }

    @Test func helperPidIsProtected() {
        let table = tableWithHostShell(environment: [])
        let previous = HostProcessIdentity.helperPID
        HostProcessIdentity.helperPID = Self.host
        defer { HostProcessIdentity.helperPID = previous }
        let plan = StopPlan(target: .processTree(Self.host), anchor: table.records[Self.host]?.stamp)
        guard case .refuse = ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) else {
            Issue.record("BattyHost must never be stopped")
            return
        }
    }
}
