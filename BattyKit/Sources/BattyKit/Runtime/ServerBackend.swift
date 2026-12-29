// ServerBackend.swift

import BattyServe
import Foundation

public nonisolated enum ServerBackendEvent: Equatable, Sendable {
    case commandFinished(exitCode: Int?)
    case terminalGone
    /// The Tab's shell reported it is ready, right before the command is
    /// typed.
    case shellReady
    /// The command was given up before any of it was typed.
    case commandNotTyped
}

/// What a server's terminal runs.
public nonisolated struct ServerLaunch: Equatable, Sendable {
    public var command: String
    public var workingDirectory: String?

    public init(command: String, workingDirectory: String?) {
        self.command = command
        self.workingDirectory = workingDirectory
    }
}

public nonisolated enum ServerBackendKind: Equatable, Sendable {
    /// The command runs in a Batty terminal Tab.
    case terminal
    /// A process Batty didn't start.
    case external
    /// A server Batty runs itself, with no terminal (#0649).
    case inApp
}

/// How a tracked server runs, separate from how it is watched, so a
/// new way of running a server needs no change to the view or the monitor.
@MainActor
public protocol ServerBackend: AnyObject {
    var kind: ServerBackendKind { get }
    var canRestart: Bool { get }
    var canStop: Bool { get }
    /// True only for a backend with no terminal to own the process: closing
    /// the entry then stops the server.
    var stopsOnTearDown: Bool { get }
    var command: String? { get }
    var workingDirectory: String? { get }
    /// False once the terminal that ran the command is gone.
    var isAvailable: Bool { get }
    /// Begins delivering events and, for a terminal backend, types the
    /// command once the shell is ready.
    func start(events: @escaping (ServerBackendEvent) -> Void)
    /// Types the command again in the same terminal. False when it can't.
    func rerun() -> Bool
    /// Stops delivering events.
    func detach()
    /// What Stop may signal, given the listener found on the port, or why it
    /// must not signal anything.
    func stopDecision(listenerPid: pid_t?, table: ProcessTableReading) -> ServerStopDecision
}

/// What the Servers list knows about a server that runs inside Batty.
public nonisolated struct ServingFacts: Equatable, Sendable {
    public var root: String
    public var requestCount: Int
    public var reloadClientCount: Int
    public var lastChangeAt: Date?
    public var injectsReloadScript: Bool

    public init(root: String, requestCount: Int, reloadClientCount: Int, lastChangeAt: Date?, injectsReloadScript: Bool) {
        self.root = root
        self.requestCount = requestCount
        self.reloadClientCount = reloadClientCount
        self.lastChangeAt = lastChangeAt
        self.injectsReloadScript = injectsReloadScript
    }
}

/// A server whose listener is Batty itself (#0649). The entry never
/// scans, probes, samples or signals for it: every one of those would find
/// Batty's own pid.
@MainActor
public protocol InProcessServerBackend: ServerBackend {
    var isServing: Bool { get }
    var servingFacts: ServingFacts { get }
    func stopServing()
    /// Serves again on the same port; awaits the stopped listener's
    /// release of it first.
    func resumeServing() async throws(StaticServerError)
    /// The entry's tailnet URL while shared, so the server accepts its `Host`.
    func setTailnetURL(_ url: URL?)
}

public extension InProcessServerBackend {
    func setTailnetURL(_ url: URL?) {}
}

/// A command that waits for its shell.
@MainActor
public protocol ServerCommandDelivery: AnyObject {
    /// Gives the command up. False once it was typed.
    func cancel() -> Bool
}

/// A terminal Tab, as a server's terminal backend needs it, so tests
/// never need a live surface.
@MainActor
public protocol ServerTerminalSink: AnyObject {
    /// Types `line` once the shell reports it is ready. `events` says when it
    /// is about to, or that it never will. Nil when there is no terminal.
    func armStartupCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) -> ServerCommandDelivery?
    @discardableResult func runLine(_ line: String) -> Bool
    func addCommandFinishedObserver(_ observer: @escaping (Int?) -> Void) -> UUID
    func removeCommandFinishedObserver(_ id: UUID)
    /// True once the terminal reported that its shell exited.
    var shellExited: Bool { get }
    /// The Tab's running shell, from BattyHost or the in-process PTY; nil for
    /// libghostty-exec Tabs, before the shell has started and once it exited.
    var reportedShellPID: pid_t? { get }
    /// The process group in front in the Tab's terminal; nil when unknown.
    var foregroundPID: pid_t? { get }
}

@MainActor
public final class TabRuntimeServerTerminalSink: ServerTerminalSink {
    private weak var tab: TabRuntime?

    public init(tab: TabRuntime) {
        self.tab = tab
    }

    public func armStartupCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) -> ServerCommandDelivery? {
        guard let tab else { return nil }
        let delivery = tab.armStartupCommand(line, sink: TerminalViewStateInputSink(tab: tab), events: events)
        return TabRuntimeCommandDelivery(tab: tab, delivery: delivery)
    }

    public func runLine(_ line: String) -> Bool {
        tab?.runCommandLine(line) ?? false
    }

    public func addCommandFinishedObserver(_ observer: @escaping (Int?) -> Void) -> UUID {
        tab?.addCommandFinishedObserver(observer) ?? UUID()
    }

    public func removeCommandFinishedObserver(_ id: UUID) {
        tab?.removeCommandFinishedObserver(id)
    }

    public var shellExited: Bool {
        tab?.shellExited ?? true
    }

    public var reportedShellPID: pid_t? {
        tab?.hostBridge?.shellPID
    }

    public var foregroundPID: pid_t? { tab?.foregroundPID }
}

@MainActor
final class TabRuntimeCommandDelivery: ServerCommandDelivery {
    private weak var tab: TabRuntime?
    private let delivery: StartupCommandDelivery

    init(tab: TabRuntime, delivery: StartupCommandDelivery) {
        self.tab = tab
        self.delivery = delivery
    }

    func cancel() -> Bool {
        tab?.terminalDelegate.cancelStartupCommand(delivery) ?? true
    }
}

/// What Stop and Restart find in a server's terminal.
public nonisolated enum ServerTerminalStatus: Equatable, Sendable {
    /// The command waits for its shell; nothing was typed.
    case waiting
    /// The server's own jobs, in the order in which to stop them.
    case jobs([StopPlan])
    /// The command was typed, or its job just ended, and the terminal hasn't
    /// settled yet.
    case settling
    /// Nothing of the server runs, and the shell is in front.
    case idle
    /// Nothing of the server runs, and this program is in front.
    case busy(String)
    case refused(String)
}

@MainActor
public final class TerminalTabServerBackend: ServerBackend {
    public let tabID: UUID
    public private(set) var command: String?
    public private(set) var workingDirectory: String?
    private let lookup: (UUID) -> ServerTerminalSink?
    private var observerID: UUID?
    private var observedSink: ServerTerminalSink?
    private var events: ((ServerBackendEvent) -> Void)?

    /// Taken before the Tab was created, to find its shell by start time.
    private let spawnBaseline: ShellSpawnBaseline?

    public init(tabID: UUID, command: String, workingDirectory: String?, spawnBaseline: ShellSpawnBaseline? = nil, lookup: @escaping (UUID) -> ServerTerminalSink?) {
        self.tabID = tabID
        self.spawnBaseline = spawnBaseline
        self.command = command
        self.workingDirectory = workingDirectory
        self.lookup = lookup
    }

    public var kind: ServerBackendKind { .terminal }
    public var canRestart: Bool { true }
    public var canStop: Bool { true }
    public var stopsOnTearDown: Bool { false }
    public var isAvailable: Bool { lookup(tabID) != nil }

    private enum CommandPhase {
        /// Not typed yet.
        case waiting
        /// Typed. A job in front belongs to it.
        case typed
        /// The shell reported its end, or was back in front for two ticks.
        /// A new job in front was started by hand.
        case over
    }

    private struct PinnedJob: Equatable {
        var group: pid_t
        var leader: ProcessStamp?
    }

    private var phase: CommandPhase = .waiting
    private var delivery: ServerCommandDelivery?
    private var deliveryNumber = 0
    private var typedAt = ShellSpawnBaseline.now()
    /// The last job seen in front since the command was typed, also once it
    /// is suspended.
    private var pinnedJob: PinnedJob?
    private var idleTicks = 0
    /// Batty ended the last command, and its shell hasn't reported that yet.
    private var expectsLateFinish = false
    /// The next report is the ended command's, not the one typed since.
    private var ignoresNextFinish = false

    var isWaitingToType: Bool { phase == .waiting }

    public func update(command: String, workingDirectory: String?) {
        self.command = command
        self.workingDirectory = workingDirectory
    }

    public func start(events: @escaping (ServerBackendEvent) -> Void) {
        self.events = events
        guard let sink = attach() else {
            events(.terminalGone)
            return
        }
        arm(on: sink)
    }

    private func arm(on sink: ServerTerminalSink) {
        guard let command else { return }
        phase = .waiting
        deliveryNumber += 1
        let number = deliveryNumber
        delivery = sink.armStartupCommand(command) { [weak self] in self?.receive($0, delivery: number) }
    }

    private func receive(_ event: StartupCommandDeliveryEvent, delivery number: Int) {
        guard number == deliveryNumber else { return }
        switch event {
        case .willType:
            noteTyped()
            events?(.shellReady)
        case .refused where StartupCommandDelivery.lines(from: command ?? "").count > 1:
            break
        case .refused, .abandoned:
            phase = .over
            events?(.commandNotTyped)
        }
    }

    func noteTyped() {
        phase = .typed
        ignoresNextFinish = expectsLateFinish
        expectsLateFinish = false
        delivery = nil
        typedAt = .now()
        pinnedJob = nil
        idleTicks = 0
    }

    /// Gives up a command that wasn't typed. False once it was.
    func cancelWaitingCommand() -> Bool {
        guard phase == .waiting else { return false }
        deliveryNumber += 1
        if let delivery, !delivery.cancel() { return false }
        delivery = nil
        phase = .over
        return true
    }

    /// Puts `launch` in the place of a command that wasn't typed yet.
    func replaceWaitingCommand(with launch: ServerLaunch?) -> Bool {
        guard phase == .waiting, let sink = attach(), cancelWaitingCommand() else { return false }
        if let launch { update(command: launch.command, workingDirectory: launch.workingDirectory) }
        arm(on: sink)
        return true
    }

    public func rerun() -> Bool {
        guard let command, let sink = attach() else { return false }
        deliveryNumber += 1
        noteTyped()
        guard sink.runLine(command) else {
            phase = .over
            return false
        }
        return true
    }

    public func detach() {
        if let observerID { observedSink?.removeCommandFinishedObserver(observerID) }
        observerID = nil
        observedSink = nil
        events = nil
    }

    /// The shell reports an ended command from its next prompt, so the
    /// report for a command that Batty ended can come after the new one is
    /// typed.
    func expectLateFinish() { expectsLateFinish = true }

    private func commandFinished(_ code: Int?) {
        expectsLateFinish = false
        if ignoresNextFinish {
            ignoresNextFinish = false
            return
        }
        phase = .over
        events?(.commandFinished(exitCode: code))
    }

    private func attach() -> ServerTerminalSink? {
        guard let sink = lookup(tabID) else { return nil }
        if observerID == nil || observedSink !== sink {
            if let observerID { observedSink?.removeCommandFinishedObserver(observerID) }
            observerID = sink.addCommandFinishedObserver { [weak self] code in
                self?.commandFinished(code)
            }
            observedSink = sink
        }
        return sink
    }

    /// The Tab's shell, found once and never replaced: a later lookup could
    /// pick a newer Tab's shell that also started after the baseline. Only a
    /// shell found by this Tab's `BATTY_TAB_ID`, or a hidden-environment shell
    /// the listener descends from, is kept here. `planGroupStop` still checks
    /// that the listener descends from it. The shell BattyHost reports for
    /// this Tab is exact, so it is kept here too.
    private var shellStamp: ProcessStamp?

    /// A hint from `pinShell`, kept only once the first listener that
    /// descends from it confirms it.
    private var tentativeShell: ProcessStamp?

    /// Looks the Tab's shell up while it is likely the only one started
    /// since the baseline, and keeps the answer as a hint for Stop.
    public func pinShell(table: ProcessTableReading) {
        // Found before its first prompt, it may have replaced itself since:
        // `exec fish` in `.zshrc`.
        if let shellStamp, let shell = table.record(of: shellStamp.pid), shell.stamp == shellStamp { shellName = shell.name }
        guard shellStamp == nil, tentativeShell == nil else { return }
        let snapshot = table.snapshot()
        if let exact = exactShell(snapshot: snapshot, table: table) {
            keep(exact)
        } else if let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: spawnBaseline, snapshot: snapshot, table: table) {
            tentativeShell = found.stamp
        }
    }

    /// The shell BattyHost reports for this Tab, or the one that carries its
    /// `BATTY_TAB_ID`.
    private func exactShell(snapshot: ProcessSnapshot, table: ProcessTableReading) -> ProcessRecord? {
        ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: nil, snapshot: snapshot, table: table, reportedShellPID: lookup(tabID)?.reportedShellPID)
    }

    private var shellName = ""

    private func keep(_ shell: ProcessRecord) {
        shellStamp = shell.stamp
        shellName = shell.name
    }

    /// The hint, once the terminal's own foreground group is the one the
    /// kernel has for that shell. A process group is in one terminal only.
    private func confirmedHint(_ record: (pid_t) -> ProcessRecord?) -> ProcessRecord? {
        guard let hint = tentativeShell, let shell = record(hint.pid), shell.stamp == hint, !shell.isZombie,
              shell.tpgid > 0, lookup(tabID)?.foregroundPID == shell.tpgid else { return nil }
        return shell
    }

    /// Called on each tick: notes the job in front, and when the typed line
    /// is over in a shell that doesn't report it.
    func noteForeground(table: ProcessTableReading) {
        guard phase == .typed, let sink = lookup(tabID), !sink.shellExited, let shell = keptShell(table: table) else { return }
        switch ServerJobResolver.foreground(of: shell) {
        case .unknown: break
        case .job(let group):
            idleTicks = 0
            if pinnedJob?.group != group { pinnedJob = PinnedJob(group: group, leader: table.record(of: group)?.stamp) }
        case .shell:
            idleTicks += 1
            guard idleTicks >= 2 else { return }
            // A shell function's `$(…)` runs in the shell's own group.
            let snapshot = table.snapshot()
            if snapshot.liveMembers(ofGroup: shell.pgid).contains(where: { $0.pid != shell.pid && typedAt.precedes($0) }) { return }
            phase = .over
        }
    }

    private func keptShell(table: ProcessTableReading) -> ProcessRecord? {
        if let shellStamp {
            return table.record(of: shellStamp.pid).flatMap { $0.stamp == shellStamp && !$0.isZombie ? $0 : nil }
        }
        if let reported = lookup(tabID)?.reportedShellPID, let record = table.record(of: reported),
           table.shellParentPids.contains(record.ppid), record.uid == getuid(), !record.isZombie {
            keep(record)
            return record
        }
        guard let shell = confirmedHint(table.record(of:)) else { return nil }
        keep(shell)
        return shell
    }

    /// What of the server runs now. `listeners` hold the server's port,
    /// `planned` are the jobs this Stop already signalled, and `finished` is
    /// true once the shell reported the command's end during it.
    func terminalStatus(listeners: [pid_t], planned: [StopPlan] = [], finished: Bool = false, table: ProcessTableReading) -> ServerTerminalStatus {
        if phase == .waiting, listeners.isEmpty { return .waiting }
        let snapshot = table.snapshot()
        let shell: ProcessRecord
        switch tabShell(listener: listeners.first, snapshot: snapshot, table: table) {
        case .exited: return .refused("the shell of this server's terminal has exited")
        case .notFound: return .refused("the shell of this server's terminal was not found, so Batty can't tell whether the command still runs")
        case .found(let found): shell = found
        }
        if !shellName.isEmpty, !shell.name.isEmpty, shell.name != shellName {
            return .refused("\(shell.label) replaced the shell of this server's terminal")
        }

        var plans: [StopPlan] = []
        var refusal: String?
        func add(_ decision: ServerStopDecision) {
            switch decision {
            case .nothing: break
            case .refused(let reason): refusal = refusal ?? reason
            case .signal(let plan): if !plans.contains(where: { $0.target == plan.target }) { plans.append(plan) }
            }
        }
        for plan in planned {
            switch ServerJobResolver.check(plan, snapshot: snapshot, selfPid: table.selfPid) {
            case .gone: break
            case .proceed: add(.signal(plan))
            case .refuse(let reason): add(.refused(reason))
            }
        }
        func plan(_ group: pid_t) -> ServerStopDecision {
            if plans.contains(where: { $0.target == .processGroup(group) }) { return .nothing }
            return ServerJobResolver.planGroupStop(group: group, shell: shell, snapshot: snapshot, selfPid: table.selfPid)
        }
        if let pinnedJob, snapshot.records[pinnedJob.group].map({ $0.stamp == pinnedJob.leader }) ?? true { add(plan(pinnedJob.group)) }
        var isUnsettled = false
        var other: String?
        switch ServerJobResolver.foreground(of: shell) {
        case .unknown:
            if listeners.isEmpty, planned.isEmpty { return .refused("Batty can't tell whether the command still runs") }
        case .shell:
            isUnsettled = phase == .typed && pinnedJob == nil && planned.isEmpty && !finished
        case .job(let group):
            let members = snapshot.liveMembers(ofGroup: group)
            if members.isEmpty {
                isUnsettled = true
            } else if phase == .typed, !finished {
                add(plan(group))
            } else {
                other = (snapshot.records[group] ?? members[0]).label
            }
        }
        for listener in listeners {
            add(ServerJobResolver.planGroupStop(listener: listener, shell: shell, snapshot: snapshot, selfPid: table.selfPid))
        }
        if let refusal { return .refused(refusal) }
        if !plans.isEmpty { return .jobs(plans) }
        if let other { return planned.isEmpty ? .busy(other) : .idle }
        return isUnsettled ? .settling : .idle
    }

    /// True when the shell itself is in front, so a typed line is a command.
    func shellTakesInput(table: ProcessTableReading) -> Bool {
        guard let sink = lookup(tabID), !sink.shellExited, let shellStamp, let shell = table.record(of: shellStamp.pid),
              shell.stamp == shellStamp, !shell.isZombie, shellName.isEmpty || shell.name.isEmpty || shell.name == shellName else { return false }
        return ServerJobResolver.foreground(of: shell) == .shell
    }

    /// True while the program in front started after `moment`, as one that the
    /// shell's own prompt runs does, or has just ended and the shell isn't
    /// back in front yet.
    func frontProgramStarted(after moment: ShellSpawnBaseline, table: ProcessTableReading) -> Bool {
        guard let shell = keptShell(table: table), case .job(let group) = ServerJobResolver.foreground(of: shell) else { return false }
        return table.snapshot().liveMembers(ofGroup: group).allSatisfy(moment.precedes)
    }

    /// Whether another command of the typed line may come up after a job
    /// that Batty ended.
    var mayRunAnotherCommand: Bool {
        (command ?? "").contains { ";&|\n".contains($0) }
    }

    /// The listener's job group, only when the listener descends from this
    /// Tab's own shell and its group is not the shell's. Refuses once the
    /// Tab's terminal reports its shell exited or the Tab is gone, before
    /// any lookup, so a newer Tab's shell is never taken for this one. Also
    /// refuses when BattyHost reports a different shell than the one kept:
    /// the server's command ran in the kept shell, not the new one.
    public func stopDecision(listenerPid: pid_t?, table: ProcessTableReading) -> ServerStopDecision {
        guard let listenerPid else { return .nothing }
        let snapshot = table.snapshot()
        switch tabShell(listener: listenerPid, snapshot: snapshot, table: table) {
        case .exited: return .refused("the shell of this server's terminal has exited")
        case .notFound: return .refused("the shell of this server's terminal was not found")
        case .found(let shell):
            return ServerJobResolver.planGroupStop(listener: listenerPid, shell: shell, snapshot: snapshot, selfPid: table.selfPid)
        }
    }

    /// What this terminal has to do with a port.
    struct PortView {
        /// The listener that descends from this Tab's shell.
        var ownListener: pid_t?
        /// False when the shell can't be found, so nothing can be told.
        var isShellKnown: Bool
        var isCommandRunning: Bool
        /// The processes the shell started, while the command runs.
        var jobPids: [pid_t]
    }

    func portView(listeners: [pid_t], table: ProcessTableReading) -> PortView {
        let snapshot = table.snapshot()
        var shell: TabShell = .notFound
        var own: pid_t?
        for listener in listeners.map(Optional.some) + [nil] {
            shell = tabShell(listener: listener, snapshot: snapshot, table: table)
            guard case .found(let record) = shell else { continue }
            own = listeners.first { snapshot.descends($0, from: record.pid) }
            break
        }
        guard case .found(let record) = shell else {
            if case .exited = shell { return PortView(isShellKnown: true, isCommandRunning: false, jobPids: []) }
            return PortView(isShellKnown: false, isCommandRunning: false, jobPids: [])
        }
        let isRunning = phase == .typed || pinnedJob.map { !snapshot.liveMembers(ofGroup: $0.group).isEmpty } ?? false
        let jobs = isRunning ? snapshot.records.keys.filter { snapshot.descends($0, from: record.pid) } : []
        return PortView(ownListener: own, isShellKnown: true, isCommandRunning: isRunning, jobPids: jobs)
    }

    /// True when `pid` descends from this Tab's own shell. False when that
    /// shell exited or isn't found.
    func ownsListener(_ pid: pid_t, table: ProcessTableReading) -> Bool {
        let snapshot = table.snapshot()
        guard snapshot.records[pid] != nil, case .found(let shell) = tabShell(listener: pid, snapshot: snapshot, table: table) else { return false }
        return snapshot.descends(pid, from: shell.pid)
    }

    private enum TabShell {
        case found(ProcessRecord)
        case exited
        case notFound
    }

    private func tabShell(listener: pid_t?, snapshot: ProcessSnapshot, table: ProcessTableReading) -> TabShell {
        guard let sink = lookup(tabID), !sink.shellExited else { return .exited }
        let reported = sink.reportedShellPID
        if let shellStamp {
            if let reported, reported != shellStamp.pid { return .exited }
            guard let record = snapshot.records[shellStamp.pid], record.stamp == shellStamp, !record.isZombie else { return .exited }
            return .found(record)
        }
        // Without a listener that descends from it, a shell found by its
        // start time alone is only a guess.
        let found = listener.map { ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: spawnBaseline, listener: $0, tentative: tentativeShell, snapshot: snapshot, table: table, reportedShellPID: reported) }
            ?? exactShell(snapshot: snapshot, table: table)
        guard let shell = found ?? confirmedHint({ snapshot.records[$0] }) else { return .notFound }
        keep(shell)
        return .found(shell)
    }
}

/// A shared server (`batty server share`): a process Batty didn't start.
/// Batty watches it and never signals it.
@MainActor
public final class ExternalProcessServerBackend: ServerBackend {
    public init() {}

    public var kind: ServerBackendKind { .external }
    public var command: String? { nil }
    public var workingDirectory: String? { nil }
    public var canRestart: Bool { false }
    public var canStop: Bool { false }
    public var stopsOnTearDown: Bool { false }
    public var isAvailable: Bool { true }

    public func start(events: @escaping (ServerBackendEvent) -> Void) {}
    public func rerun() -> Bool { false }
    public func detach() {}

    public func stopDecision(listenerPid: pid_t?, table: ProcessTableReading) -> ServerStopDecision {
        .nothing
    }
}
