// CommandRunTracker.swift

import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "CommandRunTracker")

/// What Batty knows about the command a Tab was started with.
public enum CommandRunPhase: Equatable, Sendable {
    /// No command Batty can observe: a shell Tab, a Server or a Project
    /// startup command (those are typed untracked).
    case none
    /// Given, not started yet.
    case pending
    case running(startedAt: Date)
    /// Without a duration and `endedAt` when it ended while nothing told Batty.
    case exited(exitCode: Int?, durationNanos: UInt64?, endedAt: Date?)
    /// A typed command whose delivery was refused or given up.
    case notRun
    /// There was a command, and Batty can't tell whether it still runs: the
    /// terminal helper hasn't said yet, or can't know.
    case unknown

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// The command run of one Tab, kept for as long as the Tab is open, and in the
/// saved layout, so a later `pane wait` or `pane state` can read how it ended.
///
/// Two sources. A `-c` Tab's command runs under the exit-reporting wrapper:
/// it starts when the surface attaches and ends with the wrapper's report,
/// so its duration includes the shell's rc start-up. A `--wait` command is
/// typed into a shell: it starts when it is typed and ends with the first
/// OSC 133 D after that, carrying libghostty's duration.
///
/// After a relaunch the terminal helper is the source (``restore(_:)``). A
/// `-c` command is its Tab's whole Terminal Session there, so the helper knows
/// whether it runs and its status. Of a typed one it knows only the shell.
///
/// Every transition is idempotent: a call that doesn't apply to the current
/// mode and phase does nothing.
@MainActor
public final class CommandRunTracker {
    private enum Mode {
        case untracked
        case wrapped(token: UUID)
        case typed
        case restored(typed: Bool)
    }

    public private(set) var phase: CommandRunPhase = .none {
        didSet {
            guard phase != oldValue else { return }
            for observer in Array(observers.values) { observer(phase) }
        }
    }
    public private(set) var command: String?

    private var mode: Mode = .untracked
    /// When the command started, also while the phase can't say.
    private var startedAt: Date?
    /// The restored command's process in the helper. Any other one under the
    /// Tab's id is a shell that replaced it.
    private var programPID: Int32?
    private var wasPending = false
    /// The helper has said that `programPID` runs, so a Tab attached to it since
    /// shows the command.
    private var isConfirmed = false
    /// Nothing tells about the end by itself, so the helper has to be asked.
    private(set) var asksHelper = false
    /// The Tab's bridge has told of its program's end since the relaunch.
    private var endWasTold = false
    private var observers: [UUID: (CommandRunPhase) -> Void] = [:]
    private let clock: any SchedulingClock

    var observerCount: Int { observers.count }

    public init(clock: any SchedulingClock = SystemClock()) {
        self.clock = clock
    }

    func beginWrapped(command: String, token: UUID) {
        guard case .untracked = mode else { return }
        mode = .wrapped(token: token)
        self.command = command
        phase = .pending
    }

    func beginTyped(command: String) {
        guard case .untracked = mode else {
            logger.error("beginTyped: the Tab already tracks a command; ignored")
            return
        }
        mode = .typed
        self.command = command
        phase = .pending
    }

    func surfaceAttached() {
        guard case .wrapped = mode, phase == .pending else { return }
        start()
    }

    func willType() {
        guard case .typed = mode, phase == .pending else { return }
        start()
    }

    private func start() {
        let now = clock.now
        startedAt = now
        phase = .running(startedAt: now)
    }

    /// Refused can follow `willType` (input refused partway), so a running
    /// typed command that hasn't finished becomes not run too.
    func deliveryFailed() {
        guard case .typed = mode else { return }
        switch phase {
        case .pending, .running: phase = .notRun
        default: return
        }
    }

    func commandFinished(exitCode: Int?, durationNanos: UInt64) {
        guard case .typed = mode, case .running = phase else { return }
        phase = .exited(exitCode: exitCode, durationNanos: durationNanos, endedAt: clock.now)
    }

    /// True when `token` is this Tab's own and this is its first report.
    func exitReported(token: UUID, status: Int) -> Bool {
        guard case let .wrapped(own) = mode, token == own else { return false }
        let now = clock.now
        let duration: UInt64?
        switch phase {
        case .exited:
            return false
        case let .running(startedAt):
            duration = Self.nanos(from: startedAt, to: now)
        default:
            duration = nil
        }
        phase = .exited(exitCode: status, durationNanos: duration, endedAt: now)
        return true
    }

    // MARK: - Over a relaunch

    private var isTyped: Bool {
        switch mode {
        case .typed, .restored(typed: true): true
        default: false
        }
    }

    /// What the layout keeps; nil for a Tab without a command. `programPID` is
    /// the process the helper runs for this Tab, nil when it holds none.
    func record(programPID current: Int32?) -> HostLayoutSnapshot.Command? {
        typealias State = HostLayoutSnapshot.Command.State
        var record = HostLayoutSnapshot.Command()
        record.typed = isTyped ? true : nil
        switch phase {
        case .none:
            return nil
        case .notRun:
            record.state = State.notRun.rawValue
        case let .exited(exitCode, durationNanos, endedAt):
            record.state = State.exited.rawValue
            record.exitCode = exitCode
            record.durationNanos = durationNanos
            record.endedAt = endedAt
        case .pending:
            record.state = State.pending.rawValue
        case .unknown where wasPending:
            record.state = State.pending.rawValue
        case .unknown where startedAt == nil && programPID == nil && !asksHelper:
            break
        case .running, .unknown:
            record.state = State.running.rawValue
            record.startedAt = startedAt
            // `current` isn't known to be the command's while the phase isn't.
            record.pid = programPID ?? (phase.isRunning ? current : nil)
        }
        return record
    }

    /// A Tab rebuilt from the layout. Whether a command that ran then still
    /// does isn't known until ``helperAnswered(_:)``.
    func restore(_ record: HostLayoutSnapshot.Command) {
        guard case .untracked = mode else { return }
        let typed = record.typed == true
        mode = .restored(typed: typed)
        switch record.state.flatMap(HostLayoutSnapshot.Command.State.init(rawValue:)) {
        case .exited:
            phase = .exited(exitCode: record.exitCode, durationNanos: record.durationNanos, endedAt: record.endedAt)
        case .notRun:
            phase = .notRun
        case .pending where typed:
            // Its text was only in the app.
            phase = .notRun
        case .pending, .running:
            wasPending = record.state == HostLayoutSnapshot.Command.State.pending.rawValue
            startedAt = record.startedAt
            programPID = record.pid
            asksHelper = true
            phase = .unknown
        case nil:
            phase = .unknown
        }
    }

    /// Whether a close has to ask: it runs, or it may.
    var mayBeRunning: Bool {
        phase.isRunning || (phase == .unknown && asksHelper)
    }

    /// The command has ended, and it was all that its terminal ran. A typed one
    /// leaves its shell behind. For one that had ended before a relaunch, a new
    /// shell can have taken its place, so only an end told since counts.
    var endedWithItsTerminal: Bool {
        guard case .exited = phase, !isTyped else { return false }
        if case .restored = mode { return endWasTold }
        return true
    }

    /// What the helper holds for this Tab; nil when it holds nothing. `others`
    /// are the processes it runs under other ids: after a handoff it couldn't
    /// read, it keeps a running program under a new one.
    func helperAnswered(_ info: HostSessionInfo?, others: Set<Int32> = []) {
        guard asksHelper else { return }
        if let programPID, info?.pid != programPID, others.contains(programPID) {
            asksHelper = false
            phase = .unknown
            return
        }
        guard let info else {
            if wasPending {
                asksHelper = false
                phase = .notRun
            } else {
                ended(exitCode: nil)
            }
            return
        }
        guard info.state != .closing else {
            ended(exitCode: nil)
            return
        }
        guard let programPID else {
            // Perhaps the command, perhaps a shell started since.
            wasPending = false
            asksHelper = false
            return
        }
        guard info.pid == programPID else {
            ended(exitCode: nil)
            return
        }
        switch info.state {
        case .exited(let status):
            ended(exitCode: isTyped ? nil : Int(status))
        case .running where isTyped:
            asksHelper = false
        case .running:
            let start = startedAt ?? info.createdAt
            startedAt = start
            isConfirmed = true
            phase = .running(startedAt: start)
        case .closing:
            break
        }
    }

    /// What it said before is out of date now. It is asked again.
    func helperDidNotAnswer() {
        guard asksHelper, phase.isRunning else { return }
        phase = .unknown
    }

    /// Ended at a moment nobody noted.
    private func ended(exitCode: Int?) {
        asksHelper = false
        phase = .exited(exitCode: exitCode, durationNanos: nil, endedAt: nil)
    }

    /// From the Tab's bridge, about the program it was started with. While
    /// the wrapper's report or the shell's OSC 133 D is still to come, those
    /// decide, not the bridge's exit.
    func programEvent(_ event: HostProgramEvent) {
        switch event {
        case .attached:
            asksHelper = false
            if isConfirmed, phase == .unknown, let startedAt { phase = .running(startedAt: startedAt) }
        case let .exited(status, isLate):
            guard case let .restored(typed) = mode else { return }
            endWasTold = true
            switch phase {
            case let .running(startedAt) where !typed && !isLate:
                asksHelper = false
                let now = clock.now
                phase = .exited(exitCode: Int(status), durationNanos: Self.nanos(from: startedAt, to: now), endedAt: now)
            case .running, .unknown:
                ended(exitCode: phase.isRunning && !typed ? Int(status) : nil)
            default:
                break
            }
        case let .lost(mayRun, pid):
            guard phase.isRunning else { return }
            guard mayRun else {
                ended(exitCode: nil)
                return
            }
            programPID = programPID ?? pid
            isConfirmed = false
            asksHelper = true
            phase = .unknown
        }
    }

    private static func nanos(from start: Date, to end: Date) -> UInt64 {
        UInt64(max(0, end.timeIntervalSince(start)) * 1_000_000_000)
    }

    @discardableResult
    public func addObserver(_ observer: @escaping (CommandRunPhase) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }
}
