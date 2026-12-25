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
    private let capabilities: @MainActor (String) -> [String]?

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
    /// The pinned process expected under the pid (as saved before Batty
    /// quit, or as listed when the user chose it), until the first
    /// reading confirms it. Its start time goes with the open, so a server
    /// sends `exited` for a pid now held by another process; a server that
    /// ignores it is checked here against the reading's start time. A record
    /// saved with only a name is checked by name.
    private var expectedPin: RemotePinnedProcess?
    /// The start time in the first running reading of the pinned process. A
    /// pid is reused and the gateway repeats the same open after a drop, so
    /// every later reading is compared with it.
    private var confirmedStart: Date?
    /// The process in the latest running reading, whatever the target.
    private var latestRead: (pid: Int32, startedAt: Date)?
    /// The optional `process` groups from the latest `opened`.
    private var openedGroups: [String] = []

    private struct Picker {
        var continuation: CheckedContinuation<[ProcessInspector.RunningProcess]?, Never>
        var subscription: (any RemoteDataSubscription)?
    }

    /// `remoteTab` finds a Tab's remote model by id (`tabLookup($0)?.remote`).
    /// `restoredPin`, with a `.pinned` start target, is the process as the
    /// layout saved it. `capabilities` gives a server's own capability list
    /// by pin, nil while unknown.
    public init(server: RemoteServerRef, remoteTab: @escaping @MainActor (UUID) -> RemoteTabModel?,
                restoredPin: RemotePinnedProcess? = nil,
                data: any RemoteDataSubscribing = GatewayRemoteData.shared, now: @escaping () -> Date = Date.init,
                capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] }) {
        self.server = server
        self.remoteTab = remoteTab
        self.expectedPin = restoredPin
        self.data = data
        self.now = now
        self.capabilities = capabilities
    }

    /// The open every Pane builds for `target`, byte for byte, so the gateway
    /// shares one Belfry subscription between identical Panes.
    /// `startedAt` is sent only with a pid target: Belfry refuses it with any
    /// other.
    public static func open(target: ProcessTarget, interval: Duration, startedAt: Date? = nil) -> DataOpen {
        let seconds = min(max(Double(interval.components.seconds), ProcessesService.intervalRange.lowerBound),
                          ProcessesService.intervalRange.upperBound)
        let pinnedStart: Date? = if case .pid = target { startedAt } else { nil }
        return DataOpen(service: "processes", version: ProcessesService.version, topic: ProcessesService.processTopic,
                        params: try? JSONValue(encoding: ProcessParams(target: target, interval: seconds, startedAt: pinnedStart)))
    }

    // MARK: ProcessStatusSource

    public var followedPid: pid_t? {
        guard case .followingName = target, let latest, latest.runState == .running else { return nil }
        return latest.snapshot?.pid
    }

    /// Nil: this is the local process identity; a server pin is identified
    /// by `pinnedProcess` instead.
    public var pinnedIdentity: ProcessInspector.ListedIdentity? { nil }

    /// A `.pinned` target's process, saved with the layout so a relaunch
    /// can tell the pid now names another process. Nil for any other target.
    var pinnedProcess: RemotePinnedProcess? {
        guard case .pinned(let pid) = target else { return nil }
        if let snapshot = latest?.snapshot, snapshot.pid == pid, latest?.runState != .permissionDenied {
            return RemotePinnedProcess(name: snapshot.name, startedAt: confirmedStart)
        }
        return expectedPin
    }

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
    /// Pinning the process now shown (*Stop Following by Name*) expects that
    /// very process.
    public func retarget(_ newTarget: ProcessStatusPaneContent.Target?, seedPid: pid_t?) {
        var shown: RemotePinnedProcess?
        if case .pinned(let pid) = newTarget, let snapshot = latest?.snapshot, snapshot.pid == pid,
           let latestRead, latestRead.pid == Int32(pid) {
            shown = RemotePinnedProcess(name: snapshot.name, startedAt: latestRead.startedAt)
        }
        retarget(newTarget, expecting: shown)
    }

    public func pin(process: ProcessInspector.RunningProcess) {
        guard process.startSeconds > 0 else {
            retarget(.pinned(process.id), expecting: nil)
            return
        }
        let startedAt = ProcessSnapshotMapping.startDate(seconds: process.startSeconds, microseconds: process.startMicroseconds)
        retarget(.pinned(process.id), expecting: RemotePinnedProcess(name: process.name, startedAt: startedAt))
    }

    public func pin(child: ProcessInspector.ChildProcess) {
        let startedAt = ProcessSnapshotMapping.startDate(seconds: child.startSeconds, microseconds: child.startMicroseconds)
        retarget(.pinned(child.id), expecting: RemotePinnedProcess(name: child.name, startedAt: startedAt))
    }

    private func retarget(_ newTarget: ProcessStatusPaneContent.Target?, expecting pin: RemotePinnedProcess?) {
        guard !isStopped else { return }
        endSubscription()
        target = newTarget
        expectedPin = pin
        confirmedStart = nil
        latestRead = nil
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
            subscribe(.pid(Int32(pid)), startedAt: expectedPin?.startedAt)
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
            } else if model.hasGivenUp {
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

    private func subscribe(_ processTarget: ProcessTarget, startedAt: Date? = nil) {
        let subscription = data.subscribe(server: server, open: Self.open(target: processTarget, interval: interval, startedAt: startedAt),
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

    /// The pinned process is gone or its pid names another process: the
    /// exited banner over the last reading of the right one, if there was
    /// any, with nothing of the other process shown, and no more reads.
    /// `expectedPin` stays, so a layout saved now still names the process.
    private func pinnedProcessReplaced() {
        logger.info("process-status: pinned process on \(self.server.logLabel, privacy: .public) is gone or its pid was reused, tombstoning")
        subscription?.cancel()
        subscription = nil
        let last = confirmedStart == nil ? nil : latest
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
        case .opened(let opened):
            lastSeq = nil
            openedGroups = opened.groups ?? []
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
            if case .pinned = target, let expectedPin {
                guard expectedPin.isSameProcess(as: decoded) else {
                    pinnedProcessReplaced()
                    return
                }
                if decoded.runState == .running { self.expectedPin = nil }
            }
            if case .pinned = target, let confirmedStart, Self.isAnotherProcess(decoded, startedAt: confirmedStart) {
                pinnedProcessReplaced()
                return
            }
            if decoded.runState == .running, let process = decoded.process {
                latestRead = (process.pid, process.startedAt)
                if case .pinned(let pid) = target, process.pid == Int32(pid), confirmedStart == nil {
                    confirmedStart = process.startedAt
                }
            }
            if !ProcessSnapshotMapping.knownRunStates.contains(decoded.runState),
               loggedRunStates.insert(decoded.runState.rawValue).inserted {
                logger.notice("processes/1 run state \(decoded.runState.rawValue, privacy: .public) is new to this build; shown as unavailable")
            }
            var sample = ProcessSnapshotMapping.sample(from: decoded, previous: latest)
            // A server that reads the folder sends it for every target, and
            // leaves it out when it can't read it. An older server never sends
            // it, so a followed terminal's own folder stands in.
            let offersFolder = ProcessSnapshotMapping.offersWorkingDirectory(groups: openedGroups,
                                                                             capabilities: capabilities(server.pin))
            if !offersFolder, sample.runState == .running, let pid = sample.snapshot?.pid {
                sample.snapshot?.workingDirectory = followedTerminalFolder(pid: pid)
            }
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
        case .needsUser(let error):
            onStatus?(.stopped(error))
        case .notPermitted(let error):
            logger.info("processes/1 process on \(self.server.logLabel, privacy: .public) not permitted; waiting")
            onStatus?(.stopped(error))
        case .ended(let error):
            subscription = nil
            if error.kind == .gone, case .followingTab = target {
                tombstone()
            } else if error.kind == .gone, case .pinned = target, expectedPin != nil || confirmedStart != nil {
                pinnedProcessReplaced()
            } else {
                logger.info("processes/1 process on \(self.server.logLabel, privacy: .public) ended: \(error.kind.rawValue, privacy: .public)")
                onStatus?(.stopped(error))
            }
        }
    }

    /// Whether a reading of a pid is of another process than the one read
    /// there before, which started at `startedAt`. A process that could be
    /// read and no longer can is another user's (`ProcessFollower` in Belfry
    /// decides the same). A reading without a process says nothing.
    private static func isAnotherProcess(_ snapshot: BelfryProtocol.ProcessSnapshot, startedAt: Date) -> Bool {
        if snapshot.runState == .permissionDenied { return true }
        guard let read = snapshot.process?.startedAt else { return false }
        return !ProcessesService.startTimesMatch(startedAt, read)
    }

    /// A followed terminal's folder from its metadata, only while that
    /// terminal is still the one followed and its foreground process is
    /// `pid` (or unknown), so one process's folder never shows on another.
    private func followedTerminalFolder(pid: pid_t) -> String? {
        guard case .followingTab(let tabID) = target, let followedTerminalID,
              let model = remoteTab(tabID), model.terminalID == followedTerminalID,
              let metadata = model.metadata,
              let folder = metadata.workingDirectory, !folder.isEmpty else { return nil }
        if let foreground = metadata.foregroundPid, foreground != Int32(pid) { return nil }
        return folder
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
        case .interrupted, .notPermitted, .needsUser, .ended:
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

/// A process pinned on a server, as a layout saves it: its start time, which
/// Belfry checks a pid against, and its name, for a record saved before
/// start times were kept.
public nonisolated struct RemotePinnedProcess: Equatable, Sendable {
    public var name: String?
    public var startedAt: Date?

    public init(name: String?, startedAt: Date?) {
        self.name = name
        self.startedAt = startedAt
    }

    /// Whether the first reading after a relaunch is still this process.
    /// `exited` is gone. A running reading must match the start time to the
    /// whole second (`ProcessesService.startTimesMatch`; a server that
    /// ignores `startedAt` follows whatever holds the pid), else the name.
    func isSameProcess(as snapshot: BelfryProtocol.ProcessSnapshot) -> Bool {
        if snapshot.runState == .exited { return false }
        guard snapshot.runState == .running else { return true }
        if let startedAt {
            guard let read = snapshot.process?.startedAt else { return false }
            return ProcessesService.startTimesMatch(startedAt, read)
        }
        if let name { return snapshot.process?.name == name }
        return true
    }
}

/// Maps Belfry's `processes/1` payloads onto Process Status's types, so
/// Belfry types stay out of the view. A figure the server doesn't send stays
/// nil ("—"), never 0.
public enum ProcessSnapshotMapping {
    static let knownRunStates: Set<ProcessRunState> = [.running, .exited, .noForeground, .waiting, .permissionDenied]

    /// Whether a server reads each followed process's folder.
    public static func offersWorkingDirectory(groups: [String], capabilities: [String]?) -> Bool {
        RemoteOptionalGroup.isOffered(ProcessesService.Group.workingDirectory,
                                      capability: ServerCapability.processesWorkingDirectory,
                                      groups: groups, capabilities: capabilities)
    }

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
            memoryMetric: memoryMetric(d.memoryMetric),
            workingDirectory: d.workingDirectory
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
        let items = answer.files.map { ProcessInspector.OpenFileDescriptor(id: $0.fd, kind: openFileKind($0.kind), path: $0.path) }
        return ProcessStatusListing(items: items, totalCount: max(answer.totalCount, items.count))
    }

    public static func listing(from answer: ProcessChildren) -> ProcessStatusListing<ProcessInspector.ChildProcess> {
        let items = answer.children.map { child in
            let start = startComponents(child.startedAt)
            return ProcessInspector.ChildProcess(id: pid_t(child.pid), name: child.name,
                                                 startSeconds: start.seconds, startMicroseconds: start.microseconds)
        }
        return ProcessStatusListing(items: items, totalCount: max(answer.totalCount, items.count))
    }

    /// A kind this build doesn't know reads as `.other`.
    static func openFileKind(_ kind: ProcessOpenFileKind) -> ProcessInspector.OpenFileDescriptor.Kind {
        switch kind {
        case .file: .file
        case .socket: .socket
        case .pipe: .pipe
        default: .other
        }
    }

    public static func runningProcess(from row: ProcessListRow) -> ProcessInspector.RunningProcess {
        let start = startComponents(row.startedAt)
        return ProcessInspector.RunningProcess(id: pid_t(row.pid), name: row.name, executablePath: row.path,
                                               startSeconds: start.seconds, startMicroseconds: start.microseconds)
    }

    static func startComponents(_ date: Date) -> (seconds: UInt64, microseconds: UInt64) {
        let interval = max(0, date.timeIntervalSince1970)
        let seconds = interval.rounded(.down)
        return (UInt64(seconds), min(999_999, UInt64(((interval - seconds) * 1_000_000).rounded())))
    }

    static func startDate(seconds: UInt64, microseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000)
    }
}
