// SystemMetricsSnapshot.swift

import Foundation

/// Aggregate + per-core CPU utilization for one tick.
///
/// **`aggregatePercent`/`perCorePercent` are `nil`, never `0`, whenever no
/// delta baseline exists yet** — review round 1 (#0314) caught the
/// original version of this type laundering `CoreCPUDeltaTracker`'s
/// correct "no baseline" `nil` into a fabricated `0.0%`, which read as a
/// real (and wrong) measurement on the pane's first tick and after every
/// hide→show, on a machine that was actually busy. `coreCount` is tracked
/// separately, from the raw tick read (`SystemCPUReader.currentTicks(failureGate:)`),
/// so the core-count sub-label stays correct even on the one tick where
/// no percentage exists yet — it is not derived from
/// `perCorePercent?.count`, which would report `0` cores on that same
/// tick and be just as wrong as the fabricated percentage was.
public nonisolated struct CPUReading: Equatable, Sendable {
    public let aggregatePercent: Double?
    public let perCorePercent: [Double]?
    public let coreCount: Int

    public init(aggregatePercent: Double?, perCorePercent: [Double]?, coreCount: Int) {
        self.aggregatePercent = aggregatePercent
        self.perCorePercent = perCorePercent
        self.coreCount = min(max(coreCount, 0), Self.maximumCoreCount)
    }

    /// A server's count comes from outside, and the view draws a bar for each
    /// core, so a negative or absurd one is limited here, for every use.
    static let maximumCoreCount = 1_024

    public static let unavailable = CPUReading(aggregatePercent: nil, perCorePercent: nil, coreCount: 0)

    public static let minimumTopProcessCount = 10

    /// How many processes the short list shows: 1.5 for each core of the
    /// machine that was read, rounded up, so that processes below those that
    /// fill the cores are seen too. At least `minimumTopProcessCount`, also
    /// when the core count is unknown (0).
    public var topProcessCount: Int {
        max(Self.minimumTopProcessCount, coreCount + (coreCount + 1) / 2)
    }
}

/// One process-list row, already resolved to view-ready values —
/// `docs/design/system-metrics-view.md` §2/§7's three-tier name fallback
/// and "denied is '—', never 0" rule are applied by the time this type
/// exists; the view renders it, it doesn't re-derive it.
public nonisolated struct ProcessRow: Identifiable, Equatable, Sendable {
    public var id: pid_t { pid }
    public let pid: pid_t
    public let name: String
    public let path: String?
    /// `nil` means "no baseline yet or denied" — the view renders "—".
    public let cpuPercent: Double?
    /// `nil` means "denied" (`ProcessSample.isOwnershipDenied`) — the view
    /// renders "—", never `0`.
    public let physFootprintBytes: UInt64?

    public init(pid: pid_t, name: String, path: String?, cpuPercent: Double?, physFootprintBytes: UInt64?) {
        self.pid = pid
        self.name = name
        self.path = path
        self.cpuPercent = cpuPercent
        self.physFootprintBytes = physFootprintBytes
    }
}

/// The process list's sort: a column and a direction. Rows whose keys are
/// equal keep pid-ascending order in both directions, so the many denied
/// rows (no CPU, no memory) don't reshuffle between ticks.
public nonisolated struct ProcessRowSort: Equatable, Sendable {
    public enum Field: String, CaseIterable, Sendable {
        case name = "Name"
        case pid = "PID"
        case cpu = "CPU"
        case memory = "Memory"
    }

    /// The figure that chooses the top processes, highest first.
    public enum Ranking: String, Sendable {
        case cpu = "CPU"
        case memory = "Memory"
    }

    public let field: Field
    public let ascending: Bool
    /// Always the sorted column's figure for CPU and Memory. While Name or PID
    /// orders the list, the figure of the CPU or Memory column used last.
    public let ranking: Ranking

    /// `ranking` counts only for Name and PID, where nil means memory.
    public init(field: Field, ascending: Bool, ranking: Ranking? = nil) {
        self.field = field
        self.ascending = ascending
        self.ranking = switch field {
        case .cpu: .cpu
        case .memory: .memory
        case .name, .pid: ranking ?? .memory
        }
    }

    public static let `default` = ProcessRowSort(field: .memory, ascending: false)

    /// CPU sorts a denied row (`nil`) as -1 and memory as 0, so denied rows
    /// come last descending and first ascending.
    public func sorted(_ rows: [ProcessRow]) -> [ProcessRow] {
        rows.sorted { lhs, rhs in
            let order = compare(lhs, rhs)
            if order == .orderedSame { return lhs.pid < rhs.pid }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    /// The `count` rows with the highest ranking figure, whatever the
    /// column and direction. Equal figures go to the other figure, so that a
    /// tick without CPU figures still ranks by memory, then to the lower pid.
    public func top(_ rows: [ProcessRow], count: Int) -> [ProcessRow] {
        guard rows.count > count else { return rows }
        let ranked = rows.sorted { lhs, rhs in
            let (left, right) = (figures(lhs), figures(rhs))
            if left.first != right.first { return left.first > right.first }
            if left.second != right.second { return left.second > right.second }
            return lhs.pid < rhs.pid
        }
        return Array(ranked.prefix(count))
    }

    /// The rows the list shows, in this sort's order: the `count` top ones, or all.
    public func shown(_ rows: [ProcessRow], count: Int, all: Bool) -> [ProcessRow] {
        sorted(all ? rows : top(rows, count: count))
    }

    /// The header button's behaviour: the same column flips direction, a
    /// new column starts descending.
    public func toggled(for field: Field) -> ProcessRowSort {
        field == self.field
            ? ProcessRowSort(field: field, ascending: !ascending, ranking: ranking)
            : ProcessRowSort(field: field, ascending: false, ranking: ranking)
    }

    /// The ranking figure and the other one; a denied figure is below 0.
    private func figures(_ row: ProcessRow) -> (first: Double, second: Double) {
        let cpu = row.cpuPercent ?? -1
        let memory = row.physFootprintBytes.map(Double.init) ?? -1
        return ranking == .cpu ? (cpu, memory) : (memory, cpu)
    }

    private func compare(_ lhs: ProcessRow, _ rhs: ProcessRow) -> ComparisonResult {
        switch field {
        case .name:
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        case .pid:
            return Self.compare(lhs.pid, rhs.pid)
        case .cpu:
            return Self.compare(lhs.cpuPercent ?? -1, rhs.cpuPercent ?? -1)
        case .memory:
            return Self.compare(lhs.physFootprintBytes ?? 0, rhs.physFootprintBytes ?? 0)
        }
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
    }
}

/// Swap in use and swap configured. A total of 0 means swap is off, or
/// macOS hasn't made its first swap file yet.
public nonisolated struct SwapReading: Equatable, Sendable {
    public let usedBytes: UInt64
    public let totalBytes: UInt64

    public init(usedBytes: UInt64, totalBytes: UInt64) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
    }
}

/// Everything one sampling tick produces
/// (`docs/design/system-metrics-view.md` §3: thermal state, the five
/// system-wide numbers, the process sweep, and the SMC read, all taken
/// together as one tick's worth of data).
///
/// `nonisolated`, like `CPUReading`/`ProcessRow` above: `SystemMetricsSampler`
/// constructs these off the main actor, so their initializers must not
/// inherit BattyKit's package-wide default `MainActor` isolation.
public nonisolated struct SystemMetricsSnapshot: Equatable, Sendable {
    public let thermalState: ProcessInfo.ThermalState
    public let smc: SMCThermalReading
    public let cpu: CPUReading
    public let memory: MemoryReading
    public let loadAverage: LoadAverage
    public let processes: [ProcessRow]
    public let sampledAt: Date?
    /// False when the source doesn't report a thermal state; `thermalState`
    /// is then `.nominal` and not shown.
    public let hasThermalState: Bool
    /// How many processes the source counted, when that differs from
    /// `processes` (a server caps its list); nil means `processes.count`.
    public let processTotalCount: Int?
    /// nil when the source doesn't report swap.
    public let swap: SwapReading?
    /// Seconds since boot, sleep included; nil when unknown.
    public let uptimeSeconds: Int?
    /// Whether the source can report `smc` at all, so its tiles are shown
    /// (with "—" for a value it couldn't read). A server says so by its
    /// `host/1` groups or capabilities, never by the values that arrive.
    public let showsThermalSensors: Bool

    public init(
        thermalState: ProcessInfo.ThermalState,
        smc: SMCThermalReading,
        cpu: CPUReading,
        memory: MemoryReading,
        loadAverage: LoadAverage,
        processes: [ProcessRow],
        sampledAt: Date?,
        hasThermalState: Bool = true,
        processTotalCount: Int? = nil,
        swap: SwapReading? = nil,
        uptimeSeconds: Int? = nil,
        showsThermalSensors: Bool = true
    ) {
        self.thermalState = thermalState
        self.smc = smc
        self.cpu = cpu
        self.memory = memory
        self.loadAverage = loadAverage
        self.processes = processes
        self.sampledAt = sampledAt
        self.hasThermalState = hasThermalState
        self.processTotalCount = processTotalCount
        self.swap = swap
        self.uptimeSeconds = uptimeSeconds
        self.showsThermalSensors = showsThermalSensors
    }

    public var processCount: Int { max(processTotalCount ?? processes.count, processes.count) }

    /// The swap to show: nil when there is none, or when none is configured.
    public var visibleSwap: SwapReading? { swap.flatMap { $0.totalBytes > 0 ? $0 : nil } }

    func replacingProcesses(_ rows: [ProcessRow], totalCount: Int?) -> SystemMetricsSnapshot {
        SystemMetricsSnapshot(thermalState: thermalState, smc: smc, cpu: cpu, memory: memory,
                              loadAverage: loadAverage, processes: rows, sampledAt: sampledAt,
                              hasThermalState: hasThermalState, processTotalCount: totalCount,
                              swap: swap, uptimeSeconds: uptimeSeconds,
                              showsThermalSensors: showsThermalSensors)
    }

    /// The pre-first-sample state — `SystemMetricsPaneContent` starts here
    /// and replaces it with a real snapshot as soon as `setUp`/`setVisible`
    /// lands on `.active` and performs its first tick.
    public static let empty = SystemMetricsSnapshot(
        thermalState: .nominal,
        smc: .unavailable,
        cpu: .unavailable,
        memory: .unavailable,
        loadAverage: .zero,
        processes: [],
        sampledAt: nil
    )
}
