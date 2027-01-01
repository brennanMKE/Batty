// ProcessRowSortTests.swift

import Foundation
import Testing
@testable import BattyKit

struct ProcessRowSortTests {

    private func row(_ pid: pid_t, _ name: String = "p", cpu: Double? = 0, memory: UInt64? = 0) -> ProcessRow {
        ProcessRow(pid: pid, name: name, path: nil, cpuPercent: cpu, physFootprintBytes: memory)
    }

    /// Input order matches no field's ascending or descending order.
    private var fixture: [ProcessRow] {
        [
            row(3, "delta", cpu: 20, memory: 100),
            row(1, "bravo", cpu: 40, memory: 300),
            row(4, "alpha", cpu: 10, memory: 400),
            row(2, "charlie", cpu: 30, memory: 200),
        ]
    }

    private static let ascendingPids: [ProcessRowSort.Field: [pid_t]] = [
        .name: [4, 1, 2, 3],
        .pid: [1, 2, 3, 4],
        .cpu: [4, 3, 2, 1],
        .memory: [3, 2, 1, 4],
    ]

    @Test func defaultIsMemoryDescending() {
        #expect(ProcessRowSort.default == ProcessRowSort(field: .memory, ascending: false))
    }

    @Test(arguments: ProcessRowSort.Field.allCases)
    func sortsByEachFieldInBothDirections(field: ProcessRowSort.Field) throws {
        let expected = try #require(Self.ascendingPids[field])
        #expect(fixture.map(\.pid) != expected)
        #expect(fixture.map(\.pid) != Array(expected.reversed()))

        let ascending = ProcessRowSort(field: field, ascending: true).sorted(fixture)
        let descending = ProcessRowSort(field: field, ascending: false).sorted(fixture)

        #expect(ascending.map(\.pid) == expected)
        #expect(descending.map(\.pid) == Array(expected.reversed()))
    }

    @Test func equalKeysBreakTiesByPidAscendingInBothDirections() {
        let rows = [row(30, memory: 500), row(5, memory: 900), row(10, memory: 500), row(20, memory: 500)]

        let descending = ProcessRowSort(field: .memory, ascending: false).sorted(rows)
        let ascending = ProcessRowSort(field: .memory, ascending: true).sorted(rows)

        #expect(descending.map(\.pid) == [5, 10, 20, 30])
        #expect(ascending.map(\.pid) == [10, 20, 30, 5])
    }

    @Test func deniedRowsSortLastDescendingAndFirstAscending() {
        let rows = [row(1, cpu: 5, memory: 10), row(2, cpu: nil, memory: nil), row(3, cpu: 0, memory: 1)]

        for field in [ProcessRowSort.Field.cpu, .memory] {
            let descending = ProcessRowSort(field: field, ascending: false).sorted(rows)
            let ascending = ProcessRowSort(field: field, ascending: true).sorted(rows)
            #expect(descending.last?.pid == 2, "\(field)")
            #expect(ascending.first?.pid == 2, "\(field)")
        }
    }

    @Test func nameSortIgnoresCase() {
        let rows = [row(1, "beta"), row(2, "Alpha"), row(3, "gamma")]

        let sorted = ProcessRowSort(field: .name, ascending: true).sorted(rows)

        #expect(sorted.map(\.name) == ["Alpha", "beta", "gamma"])
    }

    @Test func toggledFlipsDirectionForTheSameFieldAndResetsToDescendingForANewOne() {
        let start = ProcessRowSort(field: .name, ascending: true)

        #expect(start.toggled(for: .name) == ProcessRowSort(field: .name, ascending: false))
        #expect(start.toggled(for: .name).toggled(for: .name) == start)
        #expect(start.toggled(for: .cpu) == ProcessRowSort(field: .cpu, ascending: false))
    }

    // MARK: - The top processes

    private typealias Busy = BusyProcessesFixture

    private func shownPids(_ sort: ProcessRowSort, _ rows: [ProcessRow] = Busy.rows) -> [pid_t] {
        sort.shown(rows, count: 10, all: false).map(\.pid)
    }

    @Test func topTenByMemoryAndByCPUAreDifferentProcesses() {
        #expect(shownPids(ProcessRowSort(field: .memory, ascending: false)) == Busy.topByMemory)
        #expect(shownPids(ProcessRowSort(field: .cpu, ascending: false)) == Busy.topByCPU)
        #expect(ProcessRowSort.default.shown(Busy.rows, count: 10, all: true) == ProcessRowSort.default.sorted(Busy.rows))
    }

    @Test func nameAndPIDOrderTheSameTopTen() {
        #expect(shownPids(ProcessRowSort(field: .name, ascending: true)) == [106, 104, 111, 110, 102, 107, 101, 109, 105, 112])
        #expect(shownPids(ProcessRowSort(field: .name, ascending: true, ranking: .cpu)) == [108, 103, 106, 104, 111, 102, 107, 109, 105, 112])
        #expect(shownPids(ProcessRowSort(field: .pid, ascending: true)) == Busy.topByMemory.sorted())
        #expect(shownPids(ProcessRowSort(field: .pid, ascending: false, ranking: .cpu)) == Busy.topByCPU.sorted(by: >))
    }

    @Test func ascendingOrdersTheSameTopTen() {
        #expect(shownPids(ProcessRowSort(field: .memory, ascending: true)) == [107, 104, 111, 112, 109, 106, 105, 102, 110, 101])
        #expect(shownPids(ProcessRowSort(field: .cpu, ascending: true)) == Busy.topByCPU.reversed())
    }

    @Test func aNewColumnKeepsTheRankingOfTheLastCPUOrMemoryColumn() {
        #expect(ProcessRowSort.default.ranking == .memory)
        #expect(ProcessRowSort.default.toggled(for: .name).ranking == .memory)
        let byPID = ProcessRowSort.default.toggled(for: .cpu).toggled(for: .name).toggled(for: .pid)
        #expect(byPID == ProcessRowSort(field: .pid, ascending: false, ranking: .cpu))
        #expect(byPID.toggled(for: .pid) == ProcessRowSort(field: .pid, ascending: true, ranking: .cpu))
        #expect(byPID.toggled(for: .memory).ranking == .memory)
        #expect(ProcessRowSort(field: .memory, ascending: true, ranking: .cpu).ranking == .memory)
    }

    @Test func deniedProcessesNeverDisplaceMeasuredOnes() {
        let measured = Busy.rows.filter { $0.cpuPercent != nil }
        let denied = Busy.rows.filter { $0.cpuPercent == nil }
        let idle = (201...212).map { Busy.row($0, "idle", 0, 0) }
        for field in [ProcessRowSort.Field.cpu, .memory] {
            let sort = ProcessRowSort(field: field, ascending: false)
            #expect(Set(sort.top(denied + idle, count: 10).map(\.pid)) == Set(201...210), "\(field)")
        }
        // One more than ten, so that the trim runs with only eight measured.
        let rows = denied + [Busy.row(3, "root", nil, nil)] + measured.prefix(8)
        #expect(Set(ProcessRowSort.default.top(rows, count: 10).map(\.pid)) == Set(measured.prefix(8).map(\.pid) + [1, 2]))
    }

    @Test func withoutCPUFiguresTheTopTenByCPUFallsBackToMemory() {
        let rows = Busy.rows.map { ProcessRow(pid: $0.pid, name: $0.name, path: nil, cpuPercent: nil, physFootprintBytes: $0.physFootprintBytes) }
        #expect(ProcessRowSort(field: .cpu, ascending: false).top(rows, count: 10).map(\.pid) == Busy.topByMemory)
    }

    @Test func equalFiguresGoToTheLowerPID() {
        let rows = (1...14).reversed().map { row($0, cpu: 5, memory: 500) }
        for field in ProcessRowSort.Field.allCases {
            #expect(ProcessRowSort(field: field, ascending: false).top(rows, count: 10).map(\.pid).sorted() == Array(1...10), "\(field)")
        }
    }

    @Test(arguments: [(9, 9), (10, 10), (11, 10)])
    func tenOrFewerRowsAreAllShown(count: Int, shown: Int) {
        #expect(shownPids(.default, Array(Busy.rows.prefix(count))).count == shown)
    }
}
