// RemoteSystemMetricsSource.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteSystemMetricsSource")

/// Reads a paired server's `host/1` metrics through the gateway. The server
/// pushes, so there is no clock here; pausing and stopping only message the
/// gateway (see `RemoteDataSubscribing`). It never falls back to this Mac:
/// with the remote views gate closed it reports `.gateOff` and holds nothing.
@MainActor
public final class RemoteSystemMetricsSource: SystemMetricsSource {
    public let server: RemoteServerRef
    /// Set by the content before `start`. Main-actor calls, from `start` and
    /// from gateway events.
    public var onStatus: (@MainActor (RemoteViewStatus) -> Void)?

    private let data: any RemoteDataSubscribing
    private let now: () -> Date
    private var subscription: (any RemoteDataSubscription)?
    private var onSnapshot: (@MainActor (SystemMetricsSnapshot) -> Void)?
    private var lastUpdated: Date?
    /// The last delivered snapshot's `seq` since the latest `opened`. A resume
    /// right after a pause can bring the same data twice.
    private var lastSeq: UInt64?
    private var isStopped = false

    public init(server: RemoteServerRef, data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                now: @escaping () -> Date = Date.init) {
        self.server = server
        self.data = data
        self.now = now
    }

    /// The open every Pane builds for `interval`, byte for byte, so the
    /// gateway shares one Belfry subscription between them.
    public static func open(interval: Duration) -> DataOpen {
        let whole = Double(interval.components.seconds)
        let seconds = min(max(whole, HostService.intervalRange.lowerBound), HostService.intervalRange.upperBound)
        return DataOpen(service: "host", version: HostService.version, topic: HostService.topic,
                        params: try? JSONValue(encoding: HostParams(interval: seconds)))
    }

    public func start(interval: Duration, paused: Bool, onSnapshot: @escaping @MainActor (SystemMetricsSnapshot) -> Void) {
        guard !isStopped, subscription == nil else { return }
        self.onSnapshot = onSnapshot
        let subscription = data.subscribe(server: server, open: Self.open(interval: interval), paused: paused) { [weak self] event in
            self?.handle(event)
        }
        guard let subscription else {
            logger.info("gate off for \(self.server.logLabel, privacy: .public)")
            self.onSnapshot = nil
            onStatus?(.gateOff)
            return
        }
        self.subscription = subscription
        onStatus?(.connecting)
    }

    public func setPaused(_ paused: Bool) {
        subscription?.setPaused(paused)
    }

    public func refresh() async {}

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        subscription?.cancel()
        subscription = nil
        onSnapshot = nil
        onStatus = nil
    }

    func handle(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            lastSeq = nil
            onStatus?(.live)
        case .snapshot(let seq, let json):
            if let lastSeq, seq <= lastSeq { return }
            let decoded: HostSnapshot
            do {
                decoded = try BelfryJSON.decoder().decode(HostSnapshot.self, from: json)
            } catch {
                logger.error("host/1 snapshot from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                return
            }
            lastSeq = seq
            lastUpdated = now()
            onSnapshot?(HostSnapshotMapping.snapshot(from: decoded))
            onStatus?(.live)
        case .events:
            break
        case .interrupted(let error, _, _):
            onStatus?(.interrupted(error, lastUpdated: lastUpdated))
        case .ended(let error):
            subscription = nil
            onStatus?(.stopped(error))
        }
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
    public static func snapshot(from s: HostSnapshot) -> SystemMetricsSnapshot {
        SystemMetricsSnapshot(
            thermalState: thermalState(s.thermal?.state) ?? .nominal,
            smc: .unavailable,
            cpu: CPUReading(aggregatePercent: s.cpu.aggregatePercent, perCorePercent: s.cpu.perCorePercent,
                            coreCount: s.cpu.coreCount),
            memory: memory(s.memory, pressure: s.pressure),
            loadAverage: LoadAverage(oneMinute: s.load.one, fiveMinute: s.load.five, fifteenMinute: s.load.fifteen),
            processes: [],
            sampledAt: s.sampledAt,
            hasThermalState: thermalState(s.thermal?.state) != nil
        )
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
            hasBreakdown: m.activeBytes != nil && m.wiredBytes != nil && m.compressedBytes != nil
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
