// RemoteProcessStatusSource.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteProcessStatusSource")

/// Follows one process on a paired server through Belfry's `processes/1
/// process` subscription. The server resolves the target every tick and
/// pushes, so there is no clock here. It never falls back to this Mac: with
/// the remote views gate closed it reports `.gateOff` and holds nothing.
///
/// A `.followingTab` target is resolved to its remote terminal's id once, at
/// start or retarget; from then on the source follows the terminal, not the
/// Tab, so disconnecting the Tab leaves the view following it. A pinned pid
/// or a followed name is a pid or name on the server.
@MainActor
public final class RemoteProcessStatusSource: ProcessStatusSource {
    public let server: RemoteServerRef
    /// Set by the content before `start`. Main-actor calls, from `start`,
    /// `retarget` and gateway events.
    public var onStatus: (@MainActor (RemoteViewStatus) -> Void)?

    private let remoteTab: @MainActor (UUID) -> RemoteTabModel?
    private let data: any RemoteDataSubscribing
    private let now: () -> Date

    private var target: ProcessStatusPaneContent.Target?
    private var interval: Duration = .seconds(1)
    private var onSample: (@MainActor (ProcessStatusSample) -> Void)?
    private var isPaused = true
    private var isStopped = false
    private var subscription: (any RemoteDataSubscription)?
    /// The last delivered `seq` since the latest `opened`.
    private var lastSeq: UInt64?
    private var lastUpdated: Date?
    /// The latest state, delivered or (while paused) waiting to be.
    private var latest: ProcessStatusSample?
    private var hasPendingDelivery = false
    private var terminalWait: (model: RemoteTabModel, token: UUID)?
    private var pickers: [UUID: Picker] = [:]
    private var loggedRunStates: Set<String> = []
    /// The terminal a `.followingTab` target resolved to.
    private(set) var followedTerminalID: String?

    private struct Picker {
        var continuation: CheckedContinuation<[ProcessInspector.RunningProcess]?, Never>
        var subscription: (any RemoteDataSubscription)?
    }

    /// `remoteTab` finds a Tab's remote model by id (`tabLookup($0)?.remote`).
    public init(server: RemoteServerRef, remoteTab: @escaping @MainActor (UUID) -> RemoteTabModel?,
                data: any RemoteDataSubscribing = GatewayRemoteData.shared, now: @escaping () -> Date = Date.init) {
        self.server = server
        self.remoteTab = remoteTab
        self.data = data
        self.now = now
    }

    /// The open every Pane builds for `target`, byte for byte, so the gateway
    /// shares one Belfry subscription between identical Panes.
    public static func open(target: ProcessTarget, interval: Duration) -> DataOpen {
        let seconds = min(max(Double(interval.components.seconds), ProcessesService.intervalRange.lowerBound),
                          ProcessesService.intervalRange.upperBound)
        return DataOpen(service: "processes", version: ProcessesService.version, topic: ProcessesService.processTopic,
                        params: try? JSONValue(encoding: ProcessParams(target: target, interval: seconds)))
    }

    // MARK: ProcessStatusSource

    public var followedPid: pid_t? {
        guard case .followingName = target, let latest, latest.runState == .running else { return nil }
        return latest.snapshot?.pid
    }

    /// Nil: a remote Pane isn't kept across a relaunch yet.
    public var pinnedIdentity: ProcessInspector.ListedIdentity? { nil }

    public func start(target: ProcessStatusPaneContent.Target?, interval: Duration, paused: Bool,
                      onSample: @escaping @MainActor (ProcessStatusSample) -> Void) {
        guard !isStopped, self.onSample == nil else { return }
        self.target = target
        self.interval = interval
        self.onSample = onSample
        isPaused = paused
        resolve()
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        subscription?.setPaused(paused)
        if !paused, hasPendingDelivery, let latest {
            hasPendingDelivery = false
            onSample?(latest)
        }
    }

    /// `seedPid` is ignored: the server picks a name's oldest process itself.
    public func retarget(_ newTarget: ProcessStatusPaneContent.Target?, seedPid: pid_t?) {
        guard !isStopped else { return }
        endSubscription()
        target = newTarget
        lastSeq = nil
        latest = nil
        hasPendingDelivery = false
        followedTerminalID = nil
        resolve()
    }

    public func refresh() async {}

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        endSubscription()
        for token in Array(pickers.keys) { finishPicker(token, nil) }
        onSample = nil
        onStatus = nil
        latest = nil
    }

    public func openFiles(pid: pid_t) async -> [ProcessInspector.OpenFileDescriptor]? {
        await openFileListing(pid: pid)?.items
    }

    public func children(pid: pid_t) async -> [ProcessInspector.ChildProcess]? {
        await childListing(pid: pid)?.items
    }

    public func openFileListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.OpenFileDescriptor>? {
        guard let answer = await request(ProcessesService.Request.openFiles, pid: pid),
              let decoded = try? answer.decode(ProcessOpenFiles.self) else { return nil }
        return ProcessSnapshotMapping.listing(from: decoded)
    }

    public func childListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.ChildProcess>? {
        guard let answer = await request(ProcessesService.Request.children, pid: pid),
              let decoded = try? answer.decode(ProcessChildren.self) else { return nil }
        return ProcessSnapshotMapping.listing(from: decoded)
    }

    /// A one-shot `processes/1 list` subscription: the first list answers and
    /// the subscription is cancelled. Its open is System Metrics', so the
    /// gateway shares it with any System Metrics Pane listing the server.
    /// Every path ends on an event or on `stop()`; nil when the gate is
    /// closed or the list ends or drops first.
    public func runningProcesses() async -> [ProcessInspector.RunningProcess]? {
        guard !isStopped else { return nil }
        let token = UUID()
        return await withCheckedContinuation { continuation in
            pickers[token] = Picker(continuation: continuation, subscription: nil)
            let subscription = data.subscribe(server: server, open: RemoteSystemMetricsSource.processListOpen(interval: .seconds(1)),
                                              paused: false) { [weak self] event in
                self?.handlePicker(token, event)
            }
            guard let subscription else {
                finishPicker(token, nil)
                return
            }
            if pickers[token] == nil {
                subscription.cancel()
            } else {
                pickers[token]?.subscription = subscription
            }
        }
    }

    // MARK: Resolving the target

    private func resolve() {
        switch target {
        case nil:
            settle(ProcessStatusSample(runState: .running, snapshot: nil, lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: true))
        case .pinned(let pid):
            subscribe(.pid(Int32(pid)))
        case .followingName(let name):
            subscribe(.name(name))
        case .followingTab(let tabID):
            guard let model = remoteTab(tabID), model.server.pin == server.pin else {
                logger.info("process-status: followed tab isn't a terminal on \(self.server.logLabel, privacy: .public)")
                settle(ProcessStatusSample(runState: .running, snapshot: nil, lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: true))
                return
            }
            if let terminalID = model.terminalID {
                followTerminal(terminalID)
            } else if model.hasStoppedOrEnded {
                tombstone()
            } else {
                let token = model.whenTerminalIDKnown { [weak self] terminalID in
                    guard let self else { return }
                    terminalWait = nil
                    if let terminalID { followTerminal(terminalID) } else { tombstone() }
                }
                terminalWait = (model, token)
                onStatus?(.connecting)
                record(ProcessStatusSample(runState: .waiting, snapshot: nil, lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: false))
            }
        }
    }

    private func followTerminal(_ terminalID: String) {
        followedTerminalID = terminalID
        subscribe(.terminal(id: terminalID))
    }

    private func subscribe(_ processTarget: ProcessTarget) {
        let subscription = data.subscribe(server: server, open: Self.open(target: processTarget, interval: interval),
                                          paused: isPaused) { [weak self] event in
            self?.handle(event)
        }
        guard let subscription else {
            logger.info("gate off for \(self.server.logLabel, privacy: .public)")
            onStatus?(.gateOff)
            return
        }
        self.subscription = subscription
        onStatus?(.connecting)
    }

    private func endSubscription() {
        subscription?.cancel()
        subscription = nil
        if let terminalWait {
            terminalWait.model.cancelTerminalIDWait(terminalWait.token)
            self.terminalWait = nil
        }
    }

    /// An outcome known here, with nothing to wait for from the server.
    private func settle(_ sample: ProcessStatusSample) {
        onStatus?(.live)
        record(sample)
    }

    /// The followed terminal ended or was never there: the exited banner
    /// over the last reading, as a local Tab that disappears.
    private func tombstone() {
        logger.info("process-status: followed terminal on \(self.server.logLabel, privacy: .public) is gone, tombstoning")
        let last = latest
        settle(ProcessStatusSample(runState: .exited, snapshot: last?.snapshot, lastSampleAt: last?.lastSampleAt,
                                   lastSeenAt: last?.lastSeenAt ?? last?.lastSampleAt, hasNoSelection: false))
    }

    private func record(_ sample: ProcessStatusSample) {
        latest = sample
        if isPaused {
            hasPendingDelivery = true
        } else {
            hasPendingDelivery = false
            onSample?(sample)
        }
    }

    // MARK: Events

    func handle(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            lastSeq = nil
            onStatus?(.live)
        case .snapshot(let seq, let json):
            if let lastSeq, seq <= lastSeq { return }
            let decoded: BelfryProtocol.ProcessSnapshot
            do {
                decoded = try BelfryJSON.decoder().decode(BelfryProtocol.ProcessSnapshot.self, from: json)
            } catch {
                logger.error("processes/1 process from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                return
            }
            lastSeq = seq
            lastUpdated = now()
            if !ProcessSnapshotMapping.knownRunStates.contains(decoded.runState),
               loggedRunStates.insert(decoded.runState.rawValue).inserted {
                logger.notice("processes/1 run state \(decoded.runState.rawValue, privacy: .public) is new to this build; shown as unavailable")
            }
            let sample = ProcessSnapshotMapping.sample(from: decoded, previous: latest)
            record(sample)
            onStatus?(.live)
            // A pinned pid that exited stays exited; nothing is left to read.
            if case .pinned = target, sample.runState == .exited {
                subscription?.cancel()
                subscription = nil
            }
        case .events:
            break
        case .interrupted(let error, _, _):
            onStatus?(.interrupted(error, lastUpdated: lastUpdated))
        case .notPermitted(let error):
            logger.info("processes/1 process on \(self.server.logLabel, privacy: .public) not permitted; waiting")
            onStatus?(.stopped(error))
        case .ended(let error):
            subscription = nil
            if error.kind == .gone, case .followingTab = target {
                tombstone()
            } else {
                logger.info("processes/1 process on \(self.server.logLabel, privacy: .public) ended: \(error.kind.rawValue, privacy: .public)")
                onStatus?(.stopped(error))
            }
        }
    }

    private func request(_ name: String, pid: pid_t) async -> JSONValue? {
        guard let subscription, latest?.snapshot?.pid == pid else { return nil }
        do {
            return try await subscription.request(DataRequest(name: name))
        } catch {
            if error.kind != .cancelled {
                logger.info("processes/1 \(name, privacy: .public) on \(self.server.logLabel, privacy: .public) failed: \(error.kind.rawValue, privacy: .public)")
            }
            return nil
        }
    }

    private func handlePicker(_ token: UUID, _ event: RemoteDataEvent) {
        switch event {
        case .opened, .events:
            return
        case .snapshot(_, let json):
            let list = try? BelfryJSON.decoder().decode(ProcessListSnapshot.self, from: json)
            finishPicker(token, list.map { $0.processes.map(ProcessSnapshotMapping.runningProcess(from:)) })
        case .interrupted, .notPermitted, .ended:
            finishPicker(token, nil)
        }
    }

    private func finishPicker(_ token: UUID, _ result: [ProcessInspector.RunningProcess]?) {
        guard let picker = pickers.removeValue(forKey: token) else { return }
        picker.subscription?.cancel()
        picker.continuation.resume(returning: result)
    }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here.
}

/// Maps Belfry's `processes/1` payloads onto Process Status's types, so
/// Belfry types stay out of the view. A figure the server doesn't send stays
/// nil ("—"), never 0.
public enum ProcessSnapshotMapping {
    static let knownRunStates: Set<ProcessRunState> = [.running, .exited, .noForeground, .waiting, .permissionDenied]

    /// One delivery from a snapshot and the state before it. A stale state
    /// (exited, no foreground process, waiting, unknown) keeps the last
    /// reading and dates it with when it was read, as the local source does.
    public static func sample(from s: BelfryProtocol.ProcessSnapshot, previous: ProcessStatusSample?) -> ProcessStatusSample {
        func stale(_ runState: ProcessStatusPaneContent.RunState, reading: ProcessDetail?) -> ProcessStatusSample {
            let readAt = s.lastSeenAt ?? previous?.lastSampleAt
            return ProcessStatusSample(runState: runState, snapshot: reading.map(snapshot(from:)) ?? previous?.snapshot,
                                       lastSampleAt: readAt, lastSeenAt: readAt, hasNoSelection: false)
        }
        switch s.runState {
        case .running:
            return ProcessStatusSample(runState: .running, snapshot: s.process.map(snapshot(from:)) ?? previous?.snapshot,
                                       lastSampleAt: s.sampledAt, lastSeenAt: nil, hasNoSelection: false)
        case .exited:
            return stale(.exited, reading: s.process)
        case .noForeground:
            return stale(.waiting, reading: nil)
        case .waiting:
            return stale(.waiting, reading: s.process)
        case .permissionDenied:
            guard let pid = s.pid ?? s.process?.pid else { return stale(.permissionDenied, reading: nil) }
            let identity = ProcessStatusPaneContent.Snapshot(pid: pid_t(pid), name: "pid \(pid)", listedName: nil,
                                                             executablePath: nil, commandLine: nil, cpuPercent: nil,
                                                             physFootprintBytes: nil, residentBytes: nil, threadCount: nil,
                                                             openFileCount: nil)
            return ProcessStatusSample(runState: .permissionDenied, snapshot: identity, lastSampleAt: s.sampledAt,
                                       lastSeenAt: nil, hasNoSelection: false)
        default:
            return stale(.unavailable, reading: nil)
        }
    }

    public static func snapshot(from d: ProcessDetail) -> ProcessStatusPaneContent.Snapshot {
        ProcessStatusPaneContent.Snapshot(
            pid: pid_t(d.pid),
            name: d.name,
            listedName: d.name,
            executablePath: d.path,
            commandLine: d.commandLine,
            cpuPercent: d.cpuPercent,
            physFootprintBytes: d.memoryBytes,
            residentBytes: d.residentBytes,
            threadCount: d.threadCount,
            openFileCount: d.openFileCount,
            commandLineTruncated: d.commandLineTruncated ?? false,
            memoryMetric: memoryMetric(d.memoryMetric)
        )
    }

    static func memoryMetric(_ metric: ProcessMemoryMetric) -> ProcessStatusPaneContent.MemoryMetric {
        switch metric {
        case .physFootprint: .physFootprint
        case .pss: .pss
        case .rss: .rss
        default: .other(metric.rawValue)
        }
    }

    public static func listing(from answer: ProcessOpenFiles) -> ProcessStatusListing<ProcessInspector.OpenFileDescriptor> {
        let items = answer.files.map { ProcessInspector.OpenFileDescriptor(id: $0.fd, isVnode: $0.kind == .file, path: $0.path) }
        return ProcessStatusListing(items: items, totalCount: max(answer.totalCount, items.count))
    }

    public static func listing(from answer: ProcessChildren) -> ProcessStatusListing<ProcessInspector.ChildProcess> {
        let items = answer.children.map { ProcessInspector.ChildProcess(id: pid_t($0.pid), name: $0.name) }
        return ProcessStatusListing(items: items, totalCount: max(answer.totalCount, items.count))
    }

    public static func runningProcess(from row: ProcessListRow) -> ProcessInspector.RunningProcess {
        let interval = max(0, row.startedAt.timeIntervalSince1970)
        let seconds = interval.rounded(.down)
        return ProcessInspector.RunningProcess(id: pid_t(row.pid), name: row.name, executablePath: row.path,
                                               startSeconds: UInt64(seconds),
                                               startMicroseconds: min(999_999, UInt64(((interval - seconds) * 1_000_000).rounded())))
    }
}
