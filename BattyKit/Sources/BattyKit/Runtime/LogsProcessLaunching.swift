// LogsProcessLaunching.swift

import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "LogsProcessLaunching")

/// Starts the `log stream` and `log show` children for a local Logs source. Injected so tests
/// never run `/usr/bin/log`.
public protocol LogsProcessLaunching: Sendable {
    /// `onStdout` is called on a background queue for each read. `onExit` is called once, after
    /// the child has exited and both of its output pipes have reached end of file, with the exit
    /// status and the start of its stderr. `label` names the child in the reap registry and logs.
    nonisolated func launch(
        executable: URL,
        arguments: [String],
        label: String,
        onStdout: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (_ status: Int32, _ stderr: String) -> Void
    ) throws -> any LogsChildProcess
}

extension LogsProcessLaunching {
    nonisolated func launch(
        executable: URL,
        arguments: [String],
        onStdout: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (_ status: Int32, _ stderr: String) -> Void
    ) throws -> any LogsChildProcess {
        try launch(executable: executable, arguments: arguments, label: "log-stream", onStdout: onStdout, onExit: onExit)
    }
}

public protocol LogsChildProcess: AnyObject, Sendable {
    /// SIGTERM, then a bounded reap that escalates to SIGKILL. Returns at once; the reap is
    /// registered with `PendingTeardownReapRegistry`, so quit drains it.
    nonisolated func stopAndReap()
}

/// Runs the child with `Process`. One process, no process group: `/usr/bin/log` forks no
/// children, and if Batty dies first `log` gets SIGPIPE on its next write and exits.
public nonisolated final class FoundationLogsProcessLauncher: LogsProcessLaunching {
    static let maxStderrBytes = 4_096

    private let holdsStandardInput: Bool
    private let reapRegistry: PendingTeardownReapRegistry
    private let reapClock: SchedulingClock
    private let reapBound: TimeInterval
    private let makeGroup: @Sendable () -> DispatchGroup

    /// - Parameter holdsStandardInput: give the child a pipe nobody writes to instead of
    ///   `/dev/null`, so a test fixture that reads stdin lives until it is killed.
    public convenience init(
        holdsStandardInput: Bool = false,
        reapRegistry: PendingTeardownReapRegistry = .shared,
        reapClock: SchedulingClock = SystemClock(),
        reapBound: TimeInterval = 1
    ) {
        self.init(holdsStandardInput: holdsStandardInput, reapRegistry: reapRegistry, reapClock: reapClock, reapBound: reapBound,
                  makeGroup: { DispatchGroup() })
    }

    /// `makeGroup` lets a test see when the group of a launch is released.
    init(
        holdsStandardInput: Bool,
        reapRegistry: PendingTeardownReapRegistry,
        reapClock: SchedulingClock,
        reapBound: TimeInterval,
        makeGroup: @escaping @Sendable () -> DispatchGroup
    ) {
        self.holdsStandardInput = holdsStandardInput
        self.reapRegistry = reapRegistry
        self.reapClock = reapClock
        self.reapBound = reapBound
        self.makeGroup = makeGroup
    }

    public func launch(
        executable: URL,
        arguments: [String],
        label: String,
        onStdout: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws -> any LogsChildProcess {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = holdsStandardInput ? Pipe() : FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let stderrText = StderrCollector(limit: Self.maxStderrBytes)
        let finished = makeGroup()
        let stdoutEnded = LeaveOnce(finished)
        let stderrEnded = LeaveOnce(finished)
        let exited = LeaveOnce(finished)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stdoutEnded.leave()
            } else {
                onStdout(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stderrEnded.leave()
            } else {
                stderrText.append(data)
            }
        }
        process.terminationHandler = { _ in exited.leave() }

        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            // An entered group keeps itself, so it would stay for good.
            for entry in [stdoutEnded, stderrEnded, exited] { entry.leave() }
            throw error
        }
        finished.notify(queue: .global(qos: .utility)) {
            onExit(process.terminationStatus, stderrText.text)
        }
        return FoundationLogsChild(process: process, label: label, registry: reapRegistry, clock: reapClock, bound: reapBound)
    }
}

nonisolated final class FoundationLogsChild: LogsChildProcess, @unchecked Sendable {
    private let process: Process
    let label: String
    private let registry: PendingTeardownReapRegistry
    private let clock: SchedulingClock
    private let bound: TimeInterval
    private let lock = NSLock()
    private var reapTask: Task<Void, Never>?

    init(process: Process, label: String = "log-stream", registry: PendingTeardownReapRegistry, clock: SchedulingClock,
         bound: TimeInterval) {
        self.process = process
        self.label = label
        self.registry = registry
        self.clock = clock
        self.bound = bound
    }

    var processIdentifier: pid_t { process.processIdentifier }

    /// Test support: the child's `Process`, for cleanup and liveness checks.
    var processForTesting: Process { process }

    func stopAndReap() {
        lock.lock()
        defer { lock.unlock() }
        guard reapTask == nil else { return }
        ProcessSignal.send(SIGTERM, to: process)
        let process = process
        let registry = registry
        let clock = clock
        let bound = bound
        let label = label
        let token = registry.register(process: process, label: label, bound: bound, clock: clock)
        reapTask = Task.detached(priority: .utility) {
            await TeardownReaper.reap(process, bound: bound, label: label, clock: clock, logger: logger, logPrefix: "logs")
            registry.deregister(token)
        }
    }

    /// Awaits the reap `stopAndReap()` started. Test support; production never waits on it.
    func awaitReapForTesting() async {
        let task = lock.withLock { reapTask }
        await task?.value
    }
}

/// One entry of a group. A failed start leaves it while a pipe's handler may do the same, and one
/// `leave()` too many ends the process.
nonisolated final class LeaveOnce: Sendable {
    private let group: DispatchGroup
    private let hasLeft = OSAllocatedUnfairLock(initialState: false)

    init(_ group: DispatchGroup) {
        self.group = group
        group.enter()
    }

    func leave() {
        let isFirst = hasLeft.withLock { left in
            defer { left = true }
            return !left
        }
        if isFirst { group.leave() }
    }
}

private nonisolated final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        lock.withLock {
            let room = limit - data.count
            guard room > 0 else { return }
            data.append(chunk.prefix(room))
        }
    }

    var text: String {
        lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}
