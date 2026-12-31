// TabForegroundTests.swift

@testable import BattyHostTestSupport
import AppKit
import Darwin
import Foundation
import GhosttyTerminal
import HostProtocol
import Testing
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattySystemSupport
@testable import BattyKitTestSupport

/// The program in front of a Tab whose PTY libghostty doesn't hold, at each
/// place that asks for it.
@MainActor
struct TabForegroundTests {
    private let testDefaults = TestDefaults()
    private let table = FakeProcessTable(tabID: UUID())
    private static let shell = FakeProcessTable.shell
    private static let program = FakeProcessTable.jobLeader
    private static let helper: pid_t = 100_300

    /// The helper starts the shell itself, without `login`.
    init() {
        table.hostPid = Self.helper
        table.records[Self.shell]?.ppid = Self.helper
    }

    private func tab(transport: any TerminalTransport, fallback: (@Sendable () -> any TerminalTransport)? = nil, table: (any ProcessTableReading)? = nil) -> TabRuntime {
        TabRuntime(
            hostBridgeFactory: HostBridgeFactory { tabID, inputs in
                HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport, fallback: fallback)
            },
            processTable: table ?? self.table
        )
    }

    private func hostTab(shellPID: pid_t? = FakeProcessTable.shell) -> TabRuntime {
        let transport = FakeTransport()
        transport.shellPID = shellPID
        return tab(transport: transport)
    }

    private func store(with tab: TabRuntime, notifier: BellNotifying? = nil) -> AppStateStore {
        let session = SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab]))))
        let store = AppStateStore(sessions: [session], notifier: notifier, preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        store.processIdentity = { pid in
            pid == Self.program ? .init(name: "top", executablePath: "/usr/bin/top") : .init(name: nil, executablePath: nil)
        }
        return store
    }

    // MARK: - The helper

    @Test func aHostTabHasTheForegroundGroupOfItsShell() {
        let tab = hostTab()
        #expect(tab.foregroundPID == Self.program)
        #expect(tab.foregroundPID(libghostty: 77) == Self.program)
        table.setForeground(Self.shell)
        #expect(tab.foregroundPID == Self.shell)
        table.setForeground(0)
        #expect(tab.foregroundPID == nil)
    }

    @Test func aRemoteTabHasNoForegroundProcess() {
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "yoyo"), request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = TabRuntime(processTable: table, remote: spec)
        #expect(tab.isRemote)
        #expect(tab.foregroundPID(libghostty: 77) == nil)
        #expect(tab.foregroundTTYName == nil)
        #expect(table.recordReads.isEmpty)
    }

    @Test func aTabWhoseShellHasNotStartedHasNone() {
        let tab = hostTab(shellPID: nil)
        #expect(tab.foregroundPID(libghostty: 77) == nil)
        #expect(tab.foregroundTTYName == nil)
        #expect(table.recordReads.isEmpty)
    }

    /// The table still holds a process under the shell's old number.
    @Test func aTabWhoseShellEndedHasNone() throws {
        let transport = HostSocketTransport(client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard))
        let tab = tab(transport: transport)
        try #require(tab.hostBridge).handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(tab.foregroundPID == nil)
        transport.handle(.created(sessionID: tab.id, pid: Self.shell))
        #expect(tab.foregroundPID == Self.program)
        transport.handle(.exited(HostExited(sessionID: tab.id, status: 0, runtimeMilliseconds: 5)))
        #expect(tab.foregroundPID == nil)
    }

    private func startedTransport(_ id: UUID) -> HostSocketTransport {
        let transport = HostSocketTransport(client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard))
        transport.attach(sessionID: id) { _ in }
        transport.handle(.created(sessionID: id, pid: Self.shell))
        return transport
    }

    @Test func anErrorThatEndsTheTabDropsTheShellsPID() {
        let id = UUID()
        let transport = startedTransport(id)
        #expect(transport.shellPID == Self.shell)
        transport.handle(.error(HostErrorReply(code: .unknownSession, message: "m", sessionID: id)))
        #expect(transport.shellPID == nil)
    }

    @Test func aRefusedPasteKeepsTheShellsPID() {
        let id = UUID()
        let transport = startedTransport(id)
        transport.handle(.error(HostErrorReply(code: .inputRefused, message: "m", sessionID: id)))
        #expect(transport.shellPID == Self.shell)
    }

    @Test func aClosedOrDetachedTransportHasNoShellPID() {
        let closed = startedTransport(UUID())
        closed.close()
        #expect(closed.shellPID == nil)
        let detached = startedTransport(UUID())
        detached.detach()
        #expect(detached.shellPID == nil)
    }

    @Test func attachingToAnExitedShellReportsNoShell() {
        let transport = HostSocketTransport(client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard))
        let id = UUID()
        transport.attach(sessionID: id) { _ in }
        func info(_ state: HostSessionInfo.State) -> HostSessionInfo {
            HostSessionInfo(id: id, pid: Self.shell, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: state)
        }
        transport.handle(.attached(info(.running)))
        #expect(transport.shellPID == Self.shell)
        transport.handle(.attached(info(.exited(status: 1))))
        #expect(transport.shellPID == nil)
    }

    @Test func aZombieShellHasNone() {
        table.records[Self.shell]?.isZombie = true
        #expect(hostTab().foregroundPID == nil)
    }

    /// The shell ended unseen, and its number went to another process.
    @Test func aNumberThatIsNoLongerTheHelpersChildHasNone() {
        let tab = hostTab()
        #expect(tab.foregroundPID == Self.program)
        table.records[Self.shell]?.ppid = 1
        #expect(tab.foregroundPID == nil)
        #expect(tab.foregroundTTYName == nil)
    }

    /// While the helper's connection is made again (#1175) nobody can say
    /// that the shell still runs.
    @Test func withoutTheHelpersConnectionThereIsNoneUntilItIsBack() {
        let tab = hostTab()
        table.hostPid = nil
        #expect(tab.foregroundPID == nil)
        table.hostPid = Self.helper
        #expect(tab.foregroundPID == Self.program)
    }

    /// A real child: closing the Tab signals its pid.
    @Test func aTabOnTheInProcessTerminalUsesItsChild() throws {
        let helper = FakeTransport()
        let inProcess = InProcessPTYTransport(spawner: CatSpawner())
        let tab = tab(transport: helper, fallback: { inProcess }, table: SystemProcessTable())
        let bridge = try #require(tab.hostBridge)
        bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        helper.emit(.unavailable("no helper"))
        #expect(bridge.isOnFallback)
        let child = try #require(inProcess.childPID)
        #expect(bridge.shellPID == child)
        #expect(tab.foregroundPID == child)
        #expect(TabRuntimeServerTerminalSink(tab: tab).reportedShellPID == child)
        #expect(tab.foregroundTTYName?.hasPrefix("/dev/tty") == true)
    }

    @Test func aTabWithoutAHostAsksLibghostty() {
        let tab = TabRuntime(hostBridgeFactory: .disabled, processTable: table)
        #expect(tab.foregroundPID(libghostty: 77) == 77)
        #expect(tab.foregroundPID(libghostty: 0) == nil)
        #expect(tab.foregroundPID == nil)
        #expect(table.recordReads.isEmpty)
    }

    @Test func oneLookReadsOneProcess() {
        let tab = hostTab()
        _ = tab.foregroundPID
        #expect(table.recordReads == [Self.shell])
        #expect(table.snapshotReads == 0)
    }

    @Test func aViewLeadsToItsTabsProgram() throws {
        let hostStore = TerminalHostStore()
        let tab = hostTab()
        let view = try #require(hostStore.terminalView(for: tab, windowID: WindowID()))
        #expect(hostStore.foregroundPID(of: view) == Self.program)
        #expect(TerminalHostStore().foregroundPID(of: view) == nil)
    }

    // MARK: - Process Status

    private func following(_ tab: TabRuntime) -> ProcessStatusPaneContent {
        ProcessStatusPaneContent(
            target: .followingTab(tab.id),
            tabLookup: { $0 == tab.id ? tab : nil },
            coreMetricsProvider: { _ in
                .success(ProcessInspector.CoreMetrics(residentBytes: 1, physFootprintBytes: 1, threadCount: 1, openFileCount: 1, cpuTicksUser: 0, cpuTicksSystem: 0))
            },
            clock: TestClock(),
            identityReader: { _ in nil },
            workingDirectoryReader: { _ in nil }
        )
    }

    @Test func followsTheProgramOfAHostTab() {
        let content = following(hostTab())
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(!content.hasNoSelection)
        #expect(content.runState == .running)
        #expect(content.snapshot?.pid == Self.program)
    }

    @Test func followsTheShellAfterTheProgramEnds() {
        let content = following(hostTab())
        defer { content.tearDown() }
        content.setUp(visible: true)
        #expect(content.snapshot?.pid == Self.program)
        table.setForeground(Self.shell)
        content.sampleNowForTesting()
        #expect(content.snapshot?.pid == Self.shell)
    }

    // MARK: - Keys and clicks

    private func shiftReturn() throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 1, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    }

    private func rewritten(_ event: NSEvent, tab: TabRuntime) throws -> NSEvent {
        let hostStore = TerminalHostStore()
        let view = try #require(hostStore.terminalView(for: tab, windowID: WindowID()))
        return PlainShellKeyRewrite.rewrite(
            event,
            in: view,
            foregroundPID: { hostStore.foregroundPID(of: $0) },
            processName: { $0 == Self.shell ? "zsh" : "claude" },
            groupMemberCount: { _ in 1 }
        )
    }

    @Test func shiftReturnAtAHostTabsPromptIsAPlainReturn() throws {
        table.setForeground(Self.shell)
        let result = try rewritten(shiftReturn(), tab: hostTab())
        #expect(!result.modifierFlags.contains(.shift))
        #expect(result.keyCode == 36)
    }

    @Test func shiftReturnInAProgramOfAHostTabIsUnchanged() throws {
        let event = try shiftReturn()
        let result = try rewritten(event, tab: hostTab())
        #expect(result === event)
    }

    private func withholdsClick(in tab: TabRuntime, captured: Bool = true) throws -> Bool {
        let hostStore = TerminalHostStore()
        let view = try #require(hostStore.terminalView(for: tab, windowID: WindowID()))
        return TerminalClickFocusMonitor.shouldWithholdClick(
            on: view,
            shiftHeld: false,
            isMouseCaptured: { _ in captured },
            foregroundPID: { hostStore.foregroundPID(of: $0) },
            process: .init(groupMembers: { [$0] }, name: { $0 == Self.shell ? "zsh" : "vim" })
        )
    }

    @Test func aClickAtAHostTabsPromptIsWithheld() throws {
        table.setForeground(Self.shell)
        #expect(try withholdsClick(in: hostTab()))
    }

    @Test func aClickInAProgramOfAHostTabPasses() throws {
        #expect(try !withholdsClick(in: hostTab()))
    }

    @Test func aClickWithoutMouseReportsLooksNothingUp() throws {
        table.setForeground(Self.shell)
        #expect(try !withholdsClick(in: hostTab(), captured: false))
        #expect(table.recordReads.isEmpty)
    }

    // MARK: - Names

    @Test func theClipboardQuestionNamesAHostTabsProgram() {
        let tab = hostTab()
        let context = store(with: tab).clipboardRequestContext(forTabID: tab.id)
        #expect(context.processName == "top")
        #expect(context.pid == Self.program)
    }

    @Test func aBellWithoutTextNamesAHostTabsProgram() {
        let tab = hostTab()
        let notifier = SpyBellNotifier()
        store(with: tab, notifier: notifier).ringBell(in: tab)
        #expect(notifier.postedBanners.map(\.body) == ["Bell from top"])
    }

    /// `/dev/null` stands in for the terminal: its device number has a name
    /// on every Mac.
    @Test func theBellRecordHasPidAndTTYOfAHostTab() throws {
        var info = stat()
        let status = stat("/dev/null", &info)
        try #require(status == 0)
        table.records[Self.shell]?.terminalDevice = info.st_rdev
        let tab = hostTab()
        let store = store(with: tab, notifier: SpyBellNotifier())
        store.ringBell(in: tab)
        let record = try #require(store.bellDecisionHistory.records.last)
        #expect(record.foregroundPid == Self.program)
        #expect(record.ttyName == "/dev/null")
    }

    @Test func theBellCaptureHasAHostTabsProgram() async throws {
        let directory = TestTemporaryDirectory.directory("TabForeground")
        defer { try? FileManager.default.removeItem(at: directory) }
        testDefaults.defaults.set(true, forKey: SettingsPreference.captureBellFeedDataKey)
        let tab = hostTab()
        let store = store(with: tab, notifier: SpyBellNotifier())
        let writer = BellCaptureWriter(directory: directory)
        store.bellCaptureWriter = writer
        store.ringBell(in: tab)
        #expect(await awaitBounded { await writer.flush() })
        let line = try #require(String(contentsOf: writer.currentFileURL, encoding: .utf8).split(separator: "\n").first)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let event = try decoder.decode(BellCaptureEvent.self, from: Data(line.utf8))
        #expect(event.foregroundProcess == BellCaptureProcess(pid: Self.program, name: "top", executablePath: "/usr/bin/top"))
    }

    @Test func copyDiagnosticsNameAHostTabsProgram() throws {
        let hostStore = TerminalHostStore()
        let tab = hostTab()
        let view = try #require(hostStore.terminalView(for: tab, windowID: WindowID()))
        let name = CopyDiagnostics.foregroundProgram(of: view, hostStore: hostStore, processName: { $0 == Self.program ? "top" : nil })
        #expect(name == "top")
    }

    // MARK: - What a close would end

    private func activity(of tab: TabRuntime, settingsShell: String = "/bin/zsh", libghostty: pid_t? = nil) -> ForegroundActivity {
        tab.localActivity(settingsShell: settingsShell, libghostty: libghostty)
    }

    @Test func aTypedProgramIsRunning() {
        #expect(activity(of: TypedProgram.tab(program: "vim")) == .running(program: "vim"))
        #expect(activity(of: TypedProgram.tab(program: nil)) == .idle)
    }

    /// Libghostty holds the PTY while Keep terminals running is off.
    @Test func aTypedProgramInATabWithoutAHostIsRunning() {
        let table = TypedProgram.table(program: "vim")
        let tab = TabRuntime(hostBridgeFactory: .disabled, processTable: table)
        #expect(activity(of: tab, libghostty: Self.program) == .running(program: "vim"))
        #expect(activity(of: tab, libghostty: Self.shell) == .idle)
    }

    @Test func oneLookReadsTwoProcessesAndNotTheTable() {
        let table = TypedProgram.table(program: "vim")
        _ = activity(of: TypedProgram.tab(table: table))
        #expect(table.recordReads == [Self.shell, Self.program])
        #expect(table.snapshotReads == 0)
    }

    @Test func aHelperInTheShellsGroupDoesNotCount() {
        let table = TypedProgram.table(program: nil)
        table.add(ProcessRecord(pid: 100_800, ppid: Self.shell, pgid: Self.shell, name: "gitstatusd"))
        #expect(activity(of: TypedProgram.tab(table: table)) == .idle)
    }

    @Test func aTerminalStartedOnAProgramIsRunning() {
        let program = TypedProgram.table(program: nil, shell: "claude", shellArguments: ["claude"])
        #expect(activity(of: TypedProgram.tab(table: program)) == .running(program: "claude"))
        let command = TypedProgram.table(program: nil, shellArguments: ["zsh", "-l", "-c", "make"])
        #expect(activity(of: TypedProgram.tab(table: command)) == .running(program: "zsh"))
    }

    @Test func anotherUsersProgramIsRunningWithoutAName() {
        let table = TypedProgram.table(program: "zsh")
        table.records[Self.program]?.uid = getuid() + 1
        table.arguments[Self.program] = ["zsh"]
        #expect(activity(of: TypedProgram.tab(table: table)) == .running(program: nil))
    }

    @Test func aNameTheKernelCutIsShownWhole() {
        let table = TypedProgram.table(program: "swift-package-ma")
        table.arguments[Self.program] = ["/usr/bin/swift-package-manager", "update"]
        #expect(activity(of: TypedProgram.tab(table: table)) == .running(program: "swift-package-manager"))
    }

    @Test func whatCantBeReadIsUnknown() {
        let gone = TypedProgram.table(program: "vim")
        gone.records[Self.program] = nil
        #expect(activity(of: TypedProgram.tab(table: gone)) == .unknown)
        let zombie = TypedProgram.table(program: "vim")
        zombie.records[Self.program]?.isZombie = true
        #expect(activity(of: TypedProgram.tab(table: zombie)) == .unknown)
        #expect(activity(of: TypedProgram.tab(table: TypedProgram.table(program: nil, shellArguments: nil))) == .unknown)
        let lost = TypedProgram.table(program: nil)
        lost.hostPid = nil
        #expect(activity(of: TypedProgram.tab(table: lost)) == .unknown)
    }

    @Test func aTabThatNeverStartedIsIdle() {
        #expect(activity(of: TypedProgram.tab(table: table, shellPID: nil)) == .idle)
        #expect(activity(of: TabRuntime(hostBridgeFactory: .disabled, processTable: table)) == .idle)
        #expect(table.recordReads.isEmpty)
    }

    @Test func aTabThatStartedAndHasNoShellYetIsUnknown() throws {
        let tab = TypedProgram.tab(table: table, shellPID: nil)
        try #require(tab.hostBridge).handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        #expect(activity(of: tab) == .unknown)
        let own = TabRuntime(hostBridgeFactory: .disabled, processTable: table)
        own.terminalDelegate.surfaceDidAttach()
        #expect(activity(of: own) == .unknown)
    }

    @Test func aShellThatEndedIsIdle() throws {
        let tab = TypedProgram.tab(table: table, shellPID: nil)
        try #require(tab.hostBridge).handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        tab.terminalDelegate.terminalDidClose(processAlive: false)
        #expect(activity(of: tab) == .idle)
    }

    /// Its Tab stays open on the last screen, and no close was reported.
    @Test func aTrackedCommandThatEndedIsIdle() throws {
        let tab = TabRuntime(command: "make", hostBridgeFactory: .disabled, processTable: table)
        tab.startWrappedCommand()
        #expect(activity(of: tab) == .running(program: "make"))
        tab.terminalDelegate.surfaceDidAttach()
        try tab.reportWrappedExit("0")
        #expect(activity(of: tab) == .idle)
        #expect(activity(of: tab, libghostty: Self.program) != .idle)
        table.records[Self.program] = nil
        #expect(activity(of: tab, libghostty: Self.program) == .idle)
    }

    @Test func aRestoredTabBeforeTheHelperAnswersIsUnknown() throws {
        let tab = TypedProgram.tab(table: table, shellPID: nil, mode: .restore)
        #expect(activity(of: tab) == .unknown)
        try #require(tab.hostBridge).resolveRestore(.attach)
        #expect(activity(of: tab) == .unknown)
        for outcome in [HostTerminalBridge.RestoreOutcome.fresh, .exited(status: 0)] {
            let over = TypedProgram.tab(table: table, shellPID: nil, mode: .restore)
            try #require(over.hostBridge).resolveRestore(outcome)
            #expect(activity(of: over) == .idle)
        }
    }

    /// Its program may still run in the helper, and a close would end it there.
    @Test func aRestoredTabWhoseHelperCouldntBeAskedIsUnknown() {
        let coordinator = HostRestoreCoordinator()
        let tab = TypedProgram.tab(table: table, shellPID: nil, mode: .restore)
        coordinator.track(tab)
        coordinator.apply(nil, client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard), store: store(with: tab))
        #expect(activity(of: tab) == .unknown)
    }

    /// The command ended before the relaunch and a new shell took its place, in
    /// which anything may run.
    @Test func aRestoredCommandThatHadEndedSaysNothingAboutItsNewShell() throws {
        let tab = TypedProgram.tab(table: table, shellPID: nil, mode: .restore)
        tab.commandRun.restore(HostLayoutSnapshot.Command(state: .exited, exitCode: 0))
        #expect(activity(of: tab) == .unknown)
        try #require(tab.hostBridge).resolveRestore(.attach)
        #expect(activity(of: tab) == .unknown)
        tab.commandRun.programEvent(.exited(status: 0, isLate: false))
        #expect(activity(of: tab) == .idle)
    }

    /// A number that went to another process, here one of another group.
    @Test func aProcessThatDoesntLeadTheGroupIsUnknown() {
        let table = TypedProgram.table(program: "zsh")
        table.arguments[Self.program] = ["-zsh"]
        #expect(activity(of: TypedProgram.tab(table: table)) == .idle)
        table.records[Self.program]?.pgid = 100_050
        #expect(activity(of: TypedProgram.tab(table: table)) == .unknown)
    }

    @Test func elvishIsUnknownWhenTheProcessTableCantBeRead() {
        let table = TypedProgram.table(program: nil, shell: "elvish", shellArguments: ["-elvish"])
        table.snapshotFails = true
        #expect(activity(of: TypedProgram.tab(table: table)) == .unknown)
    }

    @Test func theShellFromSettingsCounts() {
        let tab = TypedProgram.tab(table: TypedProgram.table(program: nil, shell: "xonsh", shellArguments: ["-xonsh"]))
        #expect(activity(of: tab) == .running(program: "xonsh"))
        #expect(activity(of: tab, settingsShell: "/opt/homebrew/bin/xonsh") == .idle)
    }

    /// Elvish runs its programs in its own group, so the leader says nothing.
    @Test func elvishIsIdleOnlyWhileItIsAlone() {
        let table = TypedProgram.table(program: nil, shell: "elvish", shellArguments: ["-elvish"])
        let tab = TypedProgram.tab(table: table)
        #expect(activity(of: tab) == .idle)
        table.add(ProcessRecord(pid: 100_800, ppid: Self.shell, pgid: Self.shell, name: "vim"))
        #expect(activity(of: tab) == .running(program: "vim"))
    }

    /// Under `login`, a shell that makes no group of its own is in root's.
    @Test func aShellInLoginsGroupIsJudgedByItself() {
        let login = FakeProcessTable.login
        let table = TypedProgram.table(program: nil, shell: "elvish", shellArguments: ["-elvish"])
        table.records[login]?.name = "login"
        table.records[Self.shell]?.ppid = login
        table.records[Self.shell]?.pgid = login
        let tab = TabRuntime(hostBridgeFactory: .disabled, processTable: table)
        #expect(activity(of: tab, libghostty: login) == .idle)
        table.add(ProcessRecord(pid: 100_800, ppid: Self.shell, pgid: login, name: "vim"))
        #expect(activity(of: tab, libghostty: login) == .running(program: "vim"))
        table.records = table.records.filter { $0.key != 100_800 && $0.key != Self.shell }
        #expect(activity(of: tab, libghostty: login) == .running(program: nil))
    }

    @Test func aRemoteTabHasNothingToEndHere() {
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "mini"), request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        #expect(activity(of: TabRuntime(processTable: table, remote: spec), libghostty: Self.program) == .idle)
        #expect(table.recordReads.isEmpty)
    }
}

/// Runs `cat` in place of the Tab's shell.
private nonisolated struct CatSpawner: PTYSpawner {
    func spawn(_ spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16) throws -> SpawnedChild {
        try ShimPTYSpawner().spawn(SpawnSpec(path: "/bin/cat", argv: ["cat"], env: [:], cwd: "/", cols: spec.cols, rows: spec.rows), xpixel: xpixel, ypixel: ypixel)
    }
}
