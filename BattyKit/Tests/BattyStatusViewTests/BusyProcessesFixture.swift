// BusyProcessesFixture.swift

import BelfryProtocol
import Foundation
@testable import BattyKit

/// 14 processes, two of them denied, whose ten with the most memory, ten with
/// the most CPU, first ten names and first ten pids are all different sets.
nonisolated enum BusyProcessesFixture {
    static let topByMemory: [pid_t] = [101, 110, 102, 105, 106, 109, 112, 111, 104, 107]
    static let topByCPU: [pid_t] = [103, 108, 105, 112, 102, 107, 111, 104, 109, 106]

    static let rows: [ProcessRow] = [
        row(101, "mike", 0.1, 1200), row(108, "alpha", 70, 20), row(102, "kilo", 35, 900), row(109, "oscar", 8, 650),
        row(103, "bravo", 90, 10), row(110, "hotel", 0.2, 1100), row(104, "echo", 12, 450), row(111, "foxtrot", 15, 500),
        row(105, "yankee", 50, 800), row(112, "zulu", 40, 550), row(106, "delta", 5, 700), row(1, "launchd", nil, nil),
        row(107, "Lima", 20, 300), row(2, "charlie", nil, nil),
    ]

    static func row(_ pid: pid_t, _ name: String, _ cpu: Double?, _ megabytes: UInt64?) -> ProcessRow {
        ProcessRow(pid: pid, name: name, path: nil, cpuPercent: cpu, physFootprintBytes: megabytes.map { $0 * 1_048_576 })
    }

    static func serverList(_ rows: [ProcessRow] = rows, totalCount: Int? = nil) -> ProcessListSnapshot {
        ProcessListSnapshot(
            processes: rows.map {
                ProcessListRow(pid: $0.pid, name: $0.name, cpuPercent: $0.cpuPercent, memoryBytes: $0.physFootprintBytes,
                               startedAt: Date(timeIntervalSince1970: 1_849_000_000))
            },
            totalCount: totalCount ?? rows.count, sampledAt: Date(timeIntervalSince1970: 1_850_000_001))
    }
}
