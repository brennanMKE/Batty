// CommandRunTracker.swift

import Foundation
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
    case exited(exitCode: Int?, durationNanos: UInt64?, endedAt: Date)
    /// A typed command whose delivery was refused or given up.
    case notRun

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// The command run of one Tab, kept for as long as the Tab is open so a
/// later `pane wait` or `pane state` can read how it ended.
///
/// Two sources. A `-c` Tab's command runs under the exit-reporting wrapper:
/// it starts when the surface attaches and ends with the wrapper's OSC 777,
/// so its duration includes the shell's rc start-up. A `--wait` command is
/// typed into a shell: it starts when it is typed and ends with the first
/// OSC 133 D after that, carrying libghostty's duration.
///
/// Every transition is idempotent: a call that doesn't apply to the current
/// mode and phase does nothing.
@MainActor
public final class CommandRunTracker {
    private enum Mode {
        case untracked
        case wrapped(token: UUID)
        case typed
    }

    public private(set) var phase: CommandRunPhase = .none {
        didSet {
            guard phase != oldValue else { return }
            for observer in Array(observers.values) { observer(phase) }
        }
    }
    public private(set) var command: String?

    private var mode: Mode = .untracked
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
        phase = .running(startedAt: clock.now)
    }

    func willType() {
        guard case .typed = mode, phase == .pending else { return }
        phase = .running(startedAt: clock.now)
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

    /// True when `title` is this Tab's own wrapper report and it is the
    /// first one; the caller then treats it as consumed.
    func exitReported(title: String, body: String) -> Bool {
        guard case let .wrapped(token) = mode, title == CommandExitNotice.reportTitle(token: token) else { return false }
        let now = clock.now
        let duration: UInt64?
        switch phase {
        case .exited:
            return false
        case let .running(startedAt):
            duration = UInt64(max(0, now.timeIntervalSince(startedAt)) * 1_000_000_000)
        default:
            duration = nil
        }
        phase = .exited(exitCode: Int(body.trimmingCharacters(in: .whitespacesAndNewlines)), durationNanos: duration, endedAt: now)
        return true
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
