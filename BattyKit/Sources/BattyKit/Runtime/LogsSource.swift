// LogsSource.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "LogsSource")

/// Where a Logs Pane's records come from. `LogsPaneContent` shows whatever its source delivers;
/// the source owns the producing work.
///
/// Contract (the System Metrics, Process Status and Git Status sources follow the same shape):
/// - `start` is called once. It stores `onEvent`. Unpaused, it begins streaming; paused, it does
///   no work and holds no resources until resumed.
/// - `setPaused(true)` stops the stream, and records already in flight are never delivered.
///   `setPaused(false)` starts a fresh stream, whose `.started` is its one fresh delivery. Both
///   are idempotent.
/// - `restart(settings:)` replaces the stream with one for the new settings; paused, it only
///   stores them. Nothing from the old stream is delivered after it returns.
/// - `stop()` is final, synchronous and idempotent. Nothing is delivered after it returns.
/// - Every delivery is a main-actor call of `onEvent`, never made from `body`, `onAppear`,
///   geometry or focus callbacks (`docs/swiftui-observation-rules.md`), and records arrive in
///   batches, never one call per record: at most every `LocalLogsSource.flushInterval` locally,
///   and one per server batch from `RemoteLogsSource`, which Belfry paces.
/// - The delivered types are Batty's own (`LogsEntry`); a remote source maps wire types onto them.
@MainActor
public protocol LogsSource: AnyObject {
    func start(settings: LogsStreamSettings, paused: Bool, onEvent: @escaping @MainActor (LogsSourceEvent) -> Void)
    func setPaused(_ paused: Bool)
    func restart(settings: LogsStreamSettings)
    func stop()
}

/// Streams this Mac's log through `/usr/bin/log stream --style ndjson`.
///
/// **Resource budget**: while unpaused with valid settings, one `log` child and one flush `Task`
/// ticking every `flushInterval`; nothing while paused, stopped, or refused. Pipe reads are split
/// and decoded on the pipe's queue into a bounded `LogsBatcher`; the main actor only drains it
/// once a tick.
///
/// **Generation guard.** Launching, pausing, restarting, stopping and the child's exit each bump
/// `generation`; every delivery path checks the generation it captured, so a late line or exit
/// from an old child is never delivered.
///
/// No log line per record or per batch: a Pane streaming Batty's own subsystem must not feed
/// itself.
@MainActor
public final class LocalLogsSource: LogsSource {
    public static let flushInterval: Duration = .milliseconds(100)

    private let launcher: any LogsProcessLaunching
    private let clock: SchedulingClock
    private var onEvent: (@MainActor (LogsSourceEvent) -> Void)?
    private var settings = LogsStreamSettings(predicate: "")
    private var isPaused = true
    private var isStopped = false
    private var child: (any LogsChildProcess)?
    private var flushTask: Task<Void, Never>?
    private var batcher: LogsBatcher?
    private var reader: StreamReader?
    private var generation = 0

    public init(
        launcher: any LogsProcessLaunching = FoundationLogsProcessLauncher(),
        clock: SchedulingClock = SystemClock()
    ) {
        self.launcher = launcher
        self.clock = clock
    }

    public func start(settings: LogsStreamSettings, paused: Bool, onEvent: @escaping @MainActor (LogsSourceEvent) -> Void) {
        guard !isStopped else { return }
        self.onEvent = onEvent
        self.settings = settings
        isPaused = paused
        if !paused {
            launch()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused {
            halt()
        } else {
            launch()
        }
    }

    public func restart(settings: LogsStreamSettings) {
        guard !isStopped else { return }
        self.settings = settings
        guard !isPaused else { return }
        halt()
        launch()
    }

    public func stop() {
        guard !isStopped else { return }
        halt()
        isStopped = true
        onEvent = nil
    }

    private func halt() {
        generation += 1
        flushTask?.cancel()
        flushTask = nil
        batcher = nil
        reader = nil
        child?.stopAndReap()
        child = nil
    }

    private func launch() {
        generation += 1
        let captured = generation
        if let message = LogsQueryValidation.error(for: settings) {
            deliver(.refused(message: message), generation: captured)
            return
        }
        let batcher = LogsBatcher()
        let reader = StreamReader()
        self.batcher = batcher
        self.reader = reader
        do {
            child = try launcher.launch(
                executable: LogsCommand.executable,
                arguments: LogsCommand.arguments(settings),
                onStdout: { [weak self] data in
                    let output = reader.read(data)
                    if !output.entries.isEmpty || output.dropped > 0 {
                        batcher.append(output.entries, dropped: output.dropped)
                    }
                    if output.isFirstLine {
                        Task { @MainActor [weak self] in
                            self?.deliver(.started, generation: captured)
                        }
                    }
                },
                onExit: { [weak self] status, stderr in
                    Task { @MainActor [weak self] in
                        self?.exited(status: status, stderr: stderr, generation: captured)
                    }
                }
            )
        } catch {
            logger.error("couldn't run log: \(error.localizedDescription, privacy: .public)")
            self.batcher = nil
            self.reader = nil
            deliver(.refused(message: "Couldn't run log: \(error.localizedDescription)"), generation: captured)
            return
        }
        logger.info("log stream started, level \(self.settings.level.rawValue, privacy: .public), predicate \(self.settings.predicate, privacy: .private)")
        let clock = clock
        let interval = Self.flushInterval
        flushTask = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.deliverPending(generation: captured)
            }
        }
    }

    private func isCurrent(_ captured: Int) -> Bool {
        captured == generation && !isPaused && !isStopped
    }

    private func deliver(_ event: LogsSourceEvent, generation captured: Int) {
        guard isCurrent(captured) else { return }
        onEvent?(event)
    }

    private func deliverPending(generation captured: Int) {
        guard isCurrent(captured), let batcher else { return }
        let (entries, dropped) = batcher.drain()
        guard !entries.isEmpty || dropped > 0 else { return }
        onEvent?(.batch(entries: entries, dropped: dropped))
    }

    private func exited(status: Int32, stderr: String, generation captured: Int) {
        guard isCurrent(captured) else { return }
        let sawLine = reader?.sawLine ?? false
        deliverPending(generation: captured)
        let event: LogsSourceEvent
        if status != 0, !sawLine {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            event = .refused(message: message.isEmpty ? "log exited with status \(status)" : message)
            logger.info("log refused the predicate, status \(status, privacy: .public)")
        } else {
            event = .ended(message: "log exited with status \(status)")
            logger.info("log stream ended, status \(status, privacy: .public)")
        }
        generation += 1
        flushTask?.cancel()
        flushTask = nil
        batcher = nil
        reader = nil
        child = nil
        onEvent?(event)
    }
}

/// The pipe-side reader for one child: a `LogsLineReader` and whether a first line has been seen.
/// Reads arrive serially on the pipe's queue; the lock covers the main actor's `sawLine` read.
private nonisolated final class StreamReader: @unchecked Sendable {
    struct Output {
        var entries: [LogsEntry]
        var dropped: UInt64
        var isFirstLine: Bool
    }

    private let lock = NSLock()
    private var lineReader = LogsLineReader()
    private var seenLine = false

    func read(_ data: Data) -> Output {
        lock.withLock {
            let output = lineReader.read(data)
            let isFirst = output.sawLine && !seenLine
            if output.sawLine { seenLine = true }
            return Output(entries: output.entries, dropped: output.dropped, isFirstLine: isFirst)
        }
    }

    var sawLine: Bool {
        lock.withLock { seenLine }
    }
}
