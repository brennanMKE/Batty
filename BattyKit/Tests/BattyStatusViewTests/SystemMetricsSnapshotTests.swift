// SystemMetricsSnapshotTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct SystemMetricsSnapshotTests {
    private func snapshot(swap: SwapReading?, uptimeSeconds: Int?) -> SystemMetricsSnapshot {
        SystemMetricsSnapshot(thermalState: .nominal, smc: .unavailable, cpu: .unavailable, memory: .unavailable,
                              loadAverage: .zero, processes: [], sampledAt: Date(timeIntervalSince1970: 1_000),
                              swap: swap, uptimeSeconds: uptimeSeconds)
    }

    @Test func emptyHasNoSwapOrUptime() {
        #expect(SystemMetricsSnapshot.empty.swap == nil)
        #expect(SystemMetricsSnapshot.empty.uptimeSeconds == nil)
        #expect(SystemMetricsSnapshot.empty.visibleSwap == nil)
    }

    @Test func zeroTotalSwapIsNotVisible() {
        #expect(snapshot(swap: SwapReading(usedBytes: 0, totalBytes: 0), uptimeSeconds: nil).visibleSwap == nil)
    }

    @Test func nonZeroSwapIsVisible() {
        let swap = SwapReading(usedBytes: 1_073_741_824, totalBytes: 4_294_967_296)
        #expect(snapshot(swap: swap, uptimeSeconds: nil).visibleSwap == swap)
    }

    @Test func replacingProcessesKeepsSwapAndUptime() {
        let swap = SwapReading(usedBytes: 1_073_741_824, totalBytes: 4_294_967_296)
        let row = ProcessRow(pid: 7, name: "seven", path: nil, cpuPercent: nil, physFootprintBytes: nil)
        let replaced = snapshot(swap: swap, uptimeSeconds: 3_725).replacingProcesses([row], totalCount: 9)
        #expect(replaced.swap == swap)
        #expect(replaced.uptimeSeconds == 3_725)
        #expect(replaced.processes == [row])
        #expect(replaced.processTotalCount == 9)
    }
}
