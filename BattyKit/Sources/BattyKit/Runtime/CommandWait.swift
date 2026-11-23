// CommandWait.swift

import Foundation

/// `--wait` types its command into the user's shell and needs the shell's
/// OSC 133 D to learn the exit status; only bash and zsh have shell
/// integration in the vendored libghostty.
public nonisolated enum CommandWaitShell {
    public static func supportsShellIntegration(_ shell: String) -> Bool {
        guard let first = shell.split(whereSeparator: \.isWhitespace).first else { return false }
        var token = String(first)
        if token.hasPrefix("-") { token.removeFirst() }
        let name = (token as NSString).lastPathComponent
        return name == "bash" || name == "zsh"
    }

    public static func basename(_ shell: String) -> String {
        guard let first = shell.split(whereSeparator: \.isWhitespace).first else { return shell }
        var token = String(first)
        if token.hasPrefix("-") { token.removeFirst() }
        return (token as NSString).lastPathComponent
    }

    /// The command as the one line delivery would type, or nil unless it is
    /// exactly one line: each typed line yields its own OSC 133 D.
    @MainActor
    public static func singleLine(_ command: String) -> String? {
        let lines = StartupCommandDelivery.lines(from: command)
        return lines.count == 1 ? lines[0] : nil
    }
}

/// The Tab a ``CommandWaiter`` types into and listens to.
@MainActor
public protocol CommandWaitTab: AnyObject {
    /// Types `line` and records it as the Tab's command run.
    func armCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void)
    var commandRunPhase: CommandRunPhase { get }
    func addCommandRunObserver(_ observer: @escaping (CommandRunPhase) -> Void) -> UUID
    func removeCommandRunObserver(_ id: UUID)
    func addClosedObserver(_ handler: @escaping () -> Void) -> UUID
    func removeClosedObserver(_ id: UUID)
    /// `--wait --notify` (#0709): ring the Bell Feed when the typed command
    /// finishes. Called before ``armCommand(_:events:)``.
    func armCommandExitNotice(for command: String)
}

@MainActor
public final class TabRuntimeCommandWaitTab: CommandWaitTab {
    private let tab: TabRuntime
    private let hostStore: TerminalHostStore

    public init(tab: TabRuntime, hostStore: TerminalHostStore = .shared) {
        self.tab = tab
        self.hostStore = hostStore
    }

    public func armCommand(_ line: String, events: @escaping (StartupCommandDeliveryEvent) -> Void) {
        tab.armTrackedCommand(line, events: events)
    }

    public func armCommandExitNotice(for command: String) {
        tab.armTypedCommandExitNotice(for: command)
    }

    public var commandRunPhase: CommandRunPhase { tab.commandRun.phase }

    public func addCommandRunObserver(_ observer: @escaping (CommandRunPhase) -> Void) -> UUID {
        tab.commandRun.addObserver(observer)
    }

    public func removeCommandRunObserver(_ id: UUID) {
        tab.commandRun.removeObserver(id)
    }

    public func addClosedObserver(_ handler: @escaping () -> Void) -> UUID {
        hostStore.addReleaseObserver(forTabID: tab.id, handler)
    }

    public func removeClosedObserver(_ id: UUID) {
        hostStore.removeReleaseObserver(id)
    }
}

public enum CommandWaitOutcome: Equatable, Sendable {
    /// `durationNanos` is nil for a wrapped command whose start was never seen.
    case exited(exitCode: Int?, durationNanos: UInt64?)
    case timedOut
    case shellNotReady
    case notStarted
    case tabClosed
    case cancelled
}

@MainActor
public enum CommandWaiter {
    /// Types `line` into `tab`'s shell and returns when the first OSC 133 D
    /// after typing arrives, or another outcome ends the wait first. Never
    /// sends anything to the Tab after arming; the command keeps running on
    /// timeout and cancellation.
    ///
    /// `startTimeout` bounds how long the shell may take to become ready
    /// before the command is typed (`.shellNotReady`); `timeout` counts from
    /// when the command is typed (`.timedOut`), so a slow start never uses
    /// up the caller's timeout.
    public static func run(
        _ line: String,
        on tab: any CommandWaitTab,
        timeout: Duration,
        startTimeout: Duration,
        clock: any SchedulingClock
    ) async -> CommandWaitOutcome {
        await observe(tab, timeout: timeout, startTimeout: startTimeout, clock: clock) {
            tab.armCommand(line) { _ in }
        }
    }

    /// Waits on the command `tab` already has (`pane wait`, #0710) and
    /// never sends it anything. Returns at once if it has exited or never
    /// ran. A running command gets `timeout` from this call; a pending one
    /// gets `startTimeout` from this call to start, then `timeout`.
    public static func wait(
        on tab: any CommandWaitTab,
        timeout: Duration,
        startTimeout: Duration,
        clock: any SchedulingClock
    ) async -> CommandWaitOutcome {
        await observe(tab, timeout: timeout, startTimeout: startTimeout, clock: clock, arm: nil)
    }

    private static func observe(
        _ tab: any CommandWaitTab,
        timeout: Duration,
        startTimeout: Duration,
        clock: any SchedulingClock,
        arm: (() -> Void)?
    ) async -> CommandWaitOutcome {
        let state = WaitState(tab: tab, timeout: timeout, startTimeout: startTimeout, clock: clock)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CommandWaitOutcome, Never>) in
                state.continuation = continuation
                if Task.isCancelled {
                    state.finish(.cancelled)
                    return
                }
                state.runToken = tab.addCommandRunObserver { [weak state] phase in
                    state?.apply(phase)
                }
                state.closedToken = tab.addClosedObserver { [weak state] in
                    state?.finish(.tabClosed)
                }
                arm?()
                state.apply(tab.commandRunPhase)
            }
        } onCancel: {
            Task { @MainActor in state.finish(.cancelled) }
        }
    }

    private final class WaitState: @unchecked Sendable {
        private enum Timer { case none, start, run }

        var continuation: CheckedContinuation<CommandWaitOutcome, Never>?
        var resumed = false
        var runToken: UUID?
        var closedToken: UUID?
        private var timer: Task<Void, Never>?
        private var timerKind: Timer = .none
        let tab: any CommandWaitTab
        let timeout: Duration
        let startTimeout: Duration
        let clock: any SchedulingClock

        init(tab: any CommandWaitTab, timeout: Duration, startTimeout: Duration, clock: any SchedulingClock) {
            self.tab = tab
            self.timeout = timeout
            self.startTimeout = startTimeout
            self.clock = clock
        }

        /// Called with the phase at the start and on every transition, so
        /// each step is idempotent.
        @MainActor
        func apply(_ phase: CommandRunPhase) {
            guard !resumed else { return }
            switch phase {
            case let .exited(exitCode, durationNanos, _):
                finish(.exited(exitCode: exitCode, durationNanos: durationNanos))
            case .none, .notRun:
                finish(.notStarted)
            case .pending:
                guard timerKind == .none else { return }
                startTimer(.start, after: startTimeout, outcome: .shellNotReady)
            case .running:
                guard timerKind != .run else { return }
                startTimer(.run, after: timeout, outcome: .timedOut)
            }
        }

        @MainActor
        private func startTimer(_ kind: Timer, after duration: Duration, outcome: CommandWaitOutcome) {
            timer?.cancel()
            timerKind = kind
            let clock = clock
            timer = Task { @MainActor [weak self] in
                await clock.sleep(for: duration)
                guard !Task.isCancelled, let self else { return }
                self.finish(outcome)
            }
        }

        @MainActor
        func finish(_ outcome: CommandWaitOutcome) {
            guard !resumed, let continuation else { return }
            resumed = true
            if let runToken { tab.removeCommandRunObserver(runToken) }
            if let closedToken { tab.removeClosedObserver(closedToken) }
            timer?.cancel()
            timer = nil
            self.continuation = nil
            continuation.resume(returning: outcome)
        }
    }
}
