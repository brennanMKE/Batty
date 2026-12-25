// RemoteSystemMetricsSource.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteSystemMetricsSource")

/// Reads a paired server's `host/1` metrics and `processes/1 list` through
/// the gateway, as two subscriptions it starts, pauses and stops together.
/// The server pushes, so there is no clock here; pausing and stopping only
/// message the gateway (see `RemoteDataSubscribing`). It never falls back to
/// this Mac: with the remote views gate closed it reports `.gateOff` and
/// holds nothing.
///
/// The two snapshots arrive at different times; each delivery is the latest
/// host snapshot carrying the latest list. Nothing is delivered before the
/// first host snapshot, whose `sampledAt` is the view's first-sample gate.
@MainActor
public final class RemoteSystemMetricsSource: SystemMetricsSource {
    public let server: RemoteServerRef
    /// Set by the content before `start`. Main-actor calls, from `start` and
    /// from gateway events.
    public var onStatus: (@MainActor (RemoteViewStatus) -> Void)?
    /// The process list's state, set like `onStatus`. It never changes the
    /// view status: a refused list leaves the host figures live.
    public var onProcessList: (@MainActor (RemoteProcessListStatus) -> Void)?

    private let data: any RemoteDataSubscribing
    private let now: () -> Date
    private let capabilities: @MainActor (String) -> [String]?
    private var hostSubscription: (any RemoteDataSubscription)?
    private var processSubscription: (any RemoteDataSubscription)?
    private var onSnapshot: (@MainActor (SystemMetricsSnapshot) -> Void)?
    private var lastUpdated: Date?
    /// Each subscription's last delivered `seq` since its latest `opened`. A
    /// resume right after a pause can bring the same data twice.
    private var hostLastSeq: UInt64?
    /// The optional `host/1` groups from the latest `opened`.
    private var hostGroups: [String] = []
    private var processLastSeq: UInt64?
    private var latestHost: SystemMetricsSnapshot?
    private var latestList: ProcessListMapping.List?
    /// The host figures are live, so nothing dims the process list beside them.
    private var isHostLive = false
    /// The server refused the list for now; the gateway opens it later.
    private var isListWaiting = false
    private var isStopped = false

    /// `capabilities` gives a server's own capability list by pin, nil while unknown.
    public init(server: RemoteServerRef, data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                now: @escaping () -> Date = Date.init,
                capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] }) {
        self.server = server
        self.data = data
        self.now = now
        self.capabilities = capabilities
    }

    /// The open every Pane builds for `interval`, byte for byte, so the
    /// gateway shares one Belfry subscription between them.
    public static func open(interval: Duration) -> DataOpen {
        let seconds = wholeSeconds(interval, in: HostService.intervalRange)
        return DataOpen(service: "host", version: HostService.version, topic: HostService.topic,
                        params: try? JSONValue(encoding: HostParams(interval: seconds)))
    }

    /// The process list's open, shared between Panes like `open(interval:)`.
    public static func processListOpen(interval: Duration) -> DataOpen {
        let seconds = wholeSeconds(interval, in: ProcessesService.intervalRange)
        return DataOpen(service: "processes", version: ProcessesService.version, topic: ProcessesService.listTopic,
                        params: try? JSONValue(encoding: ProcessListParams(interval: seconds)))
    }

    private static func wholeSeconds(_ interval: Duration, in range: ClosedRange<Double>) -> Double {
        min(max(Double(interval.components.seconds), range.lowerBound), range.upperBound)
    }

    public func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (SystemMetricsSnapshot) -> Void) {
        guard !isStopped, hostSubscription == nil else { return }
        self.onSnapshot = onSnapshot
        let host = data.subscribe(server: server, open: Self.open(interval: interval), paused: paused) { [weak self] event in
            self?.handle(event)
        }
        guard let host else {
            logger.info("gate off for \(self.server.logLabel, privacy: .public)")
            self.onSnapshot = nil
            onStatus?(.gateOff)
            return
        }
        hostSubscription = host
        onStatus?(.connecting)
        let processes = data.subscribe(server: server, open: Self.processListOpen(interval: interval),
                                       paused: paused) { [weak self] event in
            self?.handleProcesses(event)
        }
        guard let processes else {
            logger.info("no process list subscription for \(self.server.logLabel, privacy: .public)")
            onProcessList?(.unsupported)
            return
        }
        processSubscription = processes
        onProcessList?(.waiting)
    }

    public func setPaused(_ paused: Bool) {
        hostSubscription?.setPaused(paused)
        processSubscription?.setPaused(paused)
    }

    public func refresh() async {}

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        hostSubscription?.cancel()
        hostSubscription = nil
        processSubscription?.cancel()
        processSubscription = nil
        onSnapshot = nil
        onStatus = nil
        onProcessList = nil
        latestHost = nil
        latestList = nil
    }

    func handle(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened(let opened):
            hostLastSeq = nil
            hostGroups = opened.groups ?? []
            isHostLive = true
            dropOutdatedList()
            onStatus?(.live)
        case .snapshot(let seq, let json):
            if let hostLastSeq, seq <= hostLastSeq { return }
            let decoded: HostSnapshot
            do {
                decoded = try BelfryJSON.decoder().decode(HostSnapshot.self, from: json)
            } catch {
                logger.error("host/1 snapshot from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                return
            }
            hostLastSeq = seq
            lastUpdated = now()
            let sensors = HostSnapshotMapping.offersThermalSensors(groups: hostGroups,
                                                                    capabilities: capabilities(server.pin))
            latestHost = HostSnapshotMapping.snapshot(from: decoded, showsThermalSensors: sensors)
            deliver()
            onStatus?(.live)
        case .events:
            break
        case .interrupted(let error, _, _):
            isHostLive = false
            onStatus?(.interrupted(error, lastUpdated: lastUpdated))
        case .notPermitted(let error), .needsUser(let error):
            isHostLive = false
            onStatus?(.stopped(error))
        case .ended(let error):
            hostSubscription = nil
            processSubscription?.cancel()
            processSubscription = nil
            onStatus?(.stopped(error))
        }
    }

    func handleProcesses(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            processLastSeq = nil
            isListWaiting = false
        case .snapshot(let seq, let json):
            if let processLastSeq, seq <= processLastSeq { return }
            let decoded: ProcessListSnapshot
            do {
                decoded = try BelfryJSON.decoder().decode(ProcessListSnapshot.self, from: json)
            } catch {
                logger.error("processes/1 list from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                return
            }
            processLastSeq = seq
            latestList = ProcessListMapping.list(from: decoded)
            onProcessList?(.listed)
            deliver()
        case .events:
            break
        case .interrupted(let error, _, _):
            isListWaiting = error.kind == .rateLimited
            dropOutdatedList()
        case .needsUser:
            isListWaiting = true
            dropOutdatedList()
        case .notPermitted:
            latestList = nil
            onProcessList?(.notPermitted)
            deliver()
        case .ended(let error):
            processSubscription = nil
            latestList = nil
            switch error.kind {
            case .notPermitted: onProcessList?(.notPermitted)
            case .unsupportedService: onProcessList?(.unsupported)
            default: onProcessList?(.unavailable(error))
            }
            deliver()
        }
    }

    /// Rows from before a drop would pass for current ones beside live host
    /// figures. The next host snapshot is delivered without them.
    private func dropOutdatedList() {
        guard isHostLive, isListWaiting, latestList != nil else { return }
        latestList = nil
        onProcessList?(.waiting)
    }

    private func deliver() {
        guard let latestHost else { return }
        onSnapshot?(latestHost.replacingProcesses(latestList?.rows ?? [], totalCount: latestList?.totalCount))
    }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here, so it couldn't touch
    // `subscription` anyway.
}

/// Maps Belfry's `HostSnapshot` onto Batty's `SystemMetricsSnapshot`. A
/// figure the server doesn't report stays absent (nil, hidden), never a
/// fabricated 0.
public nonisolated enum HostSnapshotMapping {
    /// Whether a server reads CPU temperature and fans: its `host/1` open
    /// lists the sensors group, or its capabilities list sensors. Either one
    /// is the contract; a value that arrives without them is not shown.
    public static func offersThermalSensors(groups: [String], capabilities: [String]?) -> Bool {
        RemoteOptionalGroup.isOffered(HostService.Group.thermalSensors, capability: ServerCapability.hostThermalSensors,
                                      groups: groups, capabilities: capabilities)
    }

    public static func snapshot(from s: HostSnapshot, showsThermalSensors: Bool = false) -> SystemMetricsSnapshot {
        SystemMetricsSnapshot(
            thermalState: thermalState(s.thermal?.state) ?? .nominal,
            smc: showsThermalSensors ? sensors(s.thermal) : .unavailable,
            cpu: CPUReading(aggregatePercent: s.cpu.aggregatePercent, perCorePercent: s.cpu.perCorePercent,
                            coreCount: s.cpu.coreCount),
            memory: memory(s.memory, pressure: s.pressure),
            loadAverage: LoadAverage(oneMinute: s.load.one, fiveMinute: s.load.five, fifteenMinute: s.load.fifteen),
            processes: [],
            sampledAt: s.sampledAt,
            hasThermalState: thermalState(s.thermal?.state) != nil,
            swap: s.swap.map { SwapReading(usedBytes: $0.usedBytes, totalBytes: $0.totalBytes) },
            uptimeSeconds: s.uptimeSeconds >= 0 ? s.uptimeSeconds : nil,
            showsThermalSensors: showsThermalSensors
        )
    }

    static func sensors(_ t: HostSnapshot.Thermal?) -> SMCThermalReading {
        SMCThermalReading(cpuTemperatureCelsius: t?.cpuTemperatureCelsius, cpuTemperatureKey: nil,
                          fanCount: t?.fanCount, fanRPM: t?.fanRPM, fanKey: nil)
    }

    static func memory(_ m: HostSnapshot.Memory, pressure: HostMemoryPressure?) -> MemoryReading {
        let level: MemoryReading.PressureLevel = switch pressure {
        case .normal: .normal
        case .warn: .warn
        case .critical: .critical
        case .other, nil: .unknown
        }
        let (difference, overflow) = m.totalBytes.subtractingReportingOverflow(m.usedBytes)
        return MemoryReading(
            totalBytes: m.totalBytes,
            usedBytes: m.usedBytes,
            freeBytes: m.freeBytes ?? m.availableBytes ?? (overflow ? 0 : difference),
            activeBytes: m.activeBytes ?? 0,
            wiredBytes: m.wiredBytes ?? 0,
            compressedBytes: m.compressedBytes ?? 0,
            pressureLevel: level,
            hasBreakdown: m.activeBytes != nil && m.wiredBytes != nil && m.compressedBytes != nil,
            availableBytes: m.availableBytes
        )
    }

    static func thermalState(_ state: HostThermalState?) -> ProcessInfo.ThermalState? {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        case .other, nil: nil
        }
    }
}

/// Maps Belfry's `processes/1 list` onto Batty's `ProcessRow`s, in the
/// server's order. Absent figures stay nil ("—"), never 0.
public nonisolated enum ProcessListMapping {
    public struct List: Equatable, Sendable {
        public let rows: [ProcessRow]
        public let totalCount: Int
    }

    public static func list(from snapshot: ProcessListSnapshot) -> List {
        let rows = snapshot.processes.map(row(from:))
        return List(rows: rows, totalCount: max(snapshot.totalCount, rows.count))
    }

    public static func row(from r: ProcessListRow) -> ProcessRow {
        ProcessRow(pid: pid_t(r.pid), name: r.name, path: r.path, cpuPercent: r.cpuPercent,
                   physFootprintBytes: r.memoryBytes)
    }
}
