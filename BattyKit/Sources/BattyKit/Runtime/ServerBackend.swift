// ServerBackend.swift

import Foundation

public nonisolated enum ServerBackendEvent: Equatable, Sendable {
    case commandFinished(exitCode: Int?)
    case terminalGone
    /// The Tab's shell reported it is ready, right before the command is
    /// typed.
    case shellReady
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

/// A terminal Tab, as a server's terminal backend needs it, so tests
/// never need a live surface.
@MainActor
public protocol ServerTerminalSink: AnyObject {
    /// Types `line` once the shell reports it is ready, calling `onWillType`
    /// right before it does.
    func armStartupCommand(_ line: String, onWillType: @escaping () -> Void)
    @discardableResult func runLine(_ line: String) -> Bool
    func addCommandFinishedObserver(_ observer: @escaping (Int?) -> Void) -> UUID
    func removeCommandFinishedObserver(_ id: UUID)
    /// True once the terminal reported that its shell exited.
    var shellExited: Bool { get }
    /// The Tab's running shell, from BattyHost or the in-process PTY; nil for
    /// libghostty-exec Tabs, before the shell has started and once it exited.
    var reportedShellPID: pid_t? { get }
}

@MainActor
public final class TabRuntimeServerTerminalSink: ServerTerminalSink {
    private weak var tab: TabRuntime?

    public init(tab: TabRuntime) {
        self.tab = tab
    }

    public func armStartupCommand(_ line: String, onWillType: @escaping () -> Void) {
        tab?.armStartupCommand(line, events: { if $0 == .willType { onWillType() } })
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
        if let command {
            sink.armStartupCommand(command, onWillType: { [weak self] in self?.events?(.shellReady) })
        }
    }

    public func rerun() -> Bool {
        guard let command, let sink = attach() else { return false }
        return sink.runLine(command)
    }

    public func detach() {
        if let observerID { observedSink?.removeCommandFinishedObserver(observerID) }
        observerID = nil
        observedSink = nil
        events = nil
    }

    private func attach() -> ServerTerminalSink? {
        guard let sink = lookup(tabID) else { return nil }
        if observerID == nil || observedSink !== sink {
            if let observerID { observedSink?.removeCommandFinishedObserver(observerID) }
            observerID = sink.addCommandFinishedObserver { [weak self] code in
                self?.events?(.commandFinished(exitCode: code))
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
        guard shellStamp == nil, tentativeShell == nil else { return }
        let snapshot = table.snapshot()
        let reported = lookup(tabID)?.reportedShellPID
        if let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: spawnBaseline, snapshot: snapshot, table: table, reportedShellPID: reported) {
            tentativeShell = found.stamp
        }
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

    /// True when `pid` descends from this Tab's own shell. False when that
    /// shell exited or isn't found.
    func ownsListener(_ pid: pid_t, table: ProcessTableReading) -> Bool {
        let snapshot = table.snapshot()
        guard case .found(let shell) = tabShell(listener: pid, snapshot: snapshot, table: table) else { return false }
        return snapshot.descends(pid, from: shell.pid)
    }

    private enum TabShell {
        case found(ProcessRecord)
        case exited
        case notFound
    }

    private func tabShell(listener: pid_t, snapshot: ProcessSnapshot, table: ProcessTableReading) -> TabShell {
        guard let sink = lookup(tabID), !sink.shellExited else { return .exited }
        let reported = sink.reportedShellPID
        if let shellStamp {
            if let reported, reported != shellStamp.pid { return .exited }
            guard let record = snapshot.records[shellStamp.pid], record.stamp == shellStamp, !record.isZombie else { return .exited }
            return .found(record)
        }
        guard let found = ServerJobResolver.locateTabShell(tabID: tabID, spawnedAfter: spawnBaseline, listener: listener, tentative: tentativeShell, snapshot: snapshot, table: table, reportedShellPID: reported) else { return .notFound }
        shellStamp = found.stamp
        return .found(found)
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
