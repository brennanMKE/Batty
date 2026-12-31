// SystemMetricsProcessListLayoutTests.swift

@testable import BattyHostTestSupport
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The process list's rows and titles, laid out at the widths a row has in a
/// 240 pt Pane, just under and at the narrowest width for the PID, and in wider ones.
@MainActor
struct SystemMetricsProcessListLayoutTests {
    private typealias Row = SystemMetricsProcessRowView

    nonisolated static let widths: [CGFloat] = [212, 249, 250, 280, 400, 700]
    private static let gigabyte: UInt64 = 1_073_741_824

    private static let quiet = ProcessRow(pid: 1, name: "launchd", path: nil, cpuPercent: 0, physFootprintBytes: 1_048_576)
    private static let denied = ProcessRow(pid: 2, name: "denied", path: nil, cpuPercent: nil, physFootprintBytes: nil)
    private static let wide: [ProcessRow] = [
        ProcessRow(pid: 4_194_304, name: "swift", path: nil, cpuPercent: 100.5, physFootprintBytes: UInt64(999.9 * 1_048_576)),
        ProcessRow(pid: 4_194_304, name: "swift", path: nil, cpuPercent: 269.4, physFootprintBytes: UInt64(1023.9 * 1_048_576)),
        ProcessRow(pid: 4_194_304, name: "swift", path: nil, cpuPercent: 999.9, physFootprintBytes: 128 * gigabyte),
        ProcessRow(pid: 4_194_304, name: "swift", path: nil, cpuPercent: 12_800, physFootprintBytes: 128 * gigabyte),
    ]

    private static func view(_ row: ProcessRow, width: CGFloat) -> Row {
        Row(row: row, colors: SystemMetricsColors(palette: nil), showsPID: showsPID(width))
    }

    private static func showsPID(_ width: CGFloat) -> Bool { width >= Row.minimumWidthWithPID }

    /// The right edges of the columns after the name: PID if shown, CPU, memory.
    private static func columnEdges(_ width: CGFloat) -> [CGFloat] {
        let memory = width - 6
        let cpu = memory - Row.memoryColumnWidth - Row.columnSpacing
        let pid = cpu - Row.cpuColumnWidth - Row.columnSpacing
        return showsPID(width) ? [pid, cpu, memory] : [cpu, memory]
    }

    /// The texts of a row or of the titles, from left to right.
    private func texts(_ content: some View, width: CGFloat) async throws -> [HeaderSnapshot.TextItem] {
        let snapshot = HeaderSnapshot(content, size: CGSize(width: width, height: 60))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        let texts = snapshot.texts.sorted { $0.frame.maxX < $1.frame.maxX }
        try #require(texts.count == (Self.showsPID(width) ? 4 : 3), "\(texts)")
        return texts
    }

    @Test(arguments: widths)
    func everyFigureStaysOnOneLine(width: CGFloat) async throws {
        let normal = try await texts(Self.view(Self.quiet, width: width), width: width).dropFirst().map(\.frame.height)
        for row in Self.wide {
            let figures = try await texts(Self.view(row, width: width), width: width).dropFirst()
            #expect(figures.allSatisfy { $0.lines == 1 && !$0.isTruncated }, "\(figures)")
            // A smaller height would mean that the figure was scaled down to fit.
            #expect(zip(figures, normal).allSatisfy { abs($0.frame.height - $1) < 0.1 }, "\(figures)")
        }
    }

    @Test(arguments: widths)
    func allRowsHaveTheSameHeight(width: CGFloat) {
        let heights = ([Self.quiet, Self.denied] + Self.wide).map {
            NSHostingController(rootView: Self.view($0, width: width)).sizeThatFits(in: CGSize(width: width, height: 200)).height
        }
        #expect(heights[0] > 0 && Set(heights).count == 1, "\(heights)")
    }

    @Test(arguments: widths)
    func figuresEndAtTheirColumnsRightEdge(width: CGFloat) async throws {
        for row in [Self.quiet, Self.denied] + Self.wide {
            let figures = try await texts(Self.view(row, width: width), width: width).dropFirst()
            for (figure, edge) in zip(figures, Self.columnEdges(width)) {
                #expect(abs(figure.frame.maxX - edge) <= 1, "\(figure), column ends at \(edge)")
            }
        }
    }

    @Test(arguments: widths)
    func theHeaderLinesUpWithItsColumns(width: CGFloat) async throws {
        let edges = Self.columnEdges(width)
        let columns: [(field: ProcessRowSort.Field, width: CGFloat)] = (Self.showsPID(width) ? [(.pid, Row.pidColumnWidth)] : [])
            + [(.cpu, Row.cpuColumnWidth), (.memory, Row.memoryColumnWidth)]
        for field in ProcessRowSort.Field.allCases {
            for ascending in [true, false] {
                let header = SystemMetricsProcessListHeader(sort: ProcessRowSort(field: field, ascending: ascending), showsPID: Self.showsPID(width)) { _ in }
                let titles = try await texts(header, width: width)
                #expect(titles.allSatisfy { $0.lines == 1 && !$0.isTruncated }, "\(titles)")
                #expect(abs(titles[0].frame.minX - 6) <= 1, "\(titles)")
                for (index, column) in columns.enumerated() {
                    let frame = titles[index + 1].frame
                    // The sorted column's arrow takes the space after its title.
                    let arrow: ClosedRange<CGFloat> = column.field == field ? 5...14 : -1...1
                    #expect(arrow.contains(edges[index] - frame.maxX), "\(column.field) by \(field): \(frame)")
                    #expect(frame.minX >= edges[index] - column.width - 1, "\(column.field) by \(field): \(frame)")
                }
            }
        }
    }

    @Test(arguments: widths)
    func aLongNameIsCutAndTheFiguresAreNot(width: CGFloat) async throws {
        let row = ProcessRow(pid: 4_194_304, name: String(repeating: "customer-support-indexer-", count: 6), path: nil,
                             cpuPercent: 12_800, physFootprintBytes: 128 * Self.gigabyte)
        let texts = try await texts(Self.view(row, width: width), width: width)
        #expect(texts[0].isTruncated && texts[0].lines == 1, "\(texts[0])")
        let edges = Self.columnEdges(width)
        #expect(texts[0].frame.maxX <= edges[0] - (Self.showsPID(width) ? Row.pidColumnWidth : Row.cpuColumnWidth), "\(texts[0])")
        #expect(texts.dropFirst().allSatisfy { !$0.isTruncated && $0.lines == 1 }, "\(texts)")
        for (figure, edge) in zip(texts.dropFirst(), edges) {
            #expect(abs(figure.frame.maxX - edge) <= 1, "\(figure), column ends at \(edge)")
        }
    }

    @Test(arguments: widths)
    func aNameOfEightCharactersIsNeverCut(width: CGFloat) async throws {
        let row = ProcessRow(pid: 4_194_304, name: "examplex", path: nil, cpuPercent: 12_800, physFootprintBytes: 128 * Self.gigabyte)
        let name = try await texts(Self.view(row, width: width), width: width)[0]
        #expect(name.characters == 8 && !name.isTruncated, "\(name)")
    }

    private static func titleRow(listed: Int, total: Int? = nil, showsAll: Bool = false, server: String? = nil) -> SystemMetricsProcessesTitleRow {
        SystemMetricsProcessesTitleRow(listed: listed, total: total ?? listed, server: server, ranking: .memory, showsAll: showsAll) { _ in }
    }

    private func titleTexts(_ row: SystemMetricsProcessesTitleRow, width: CGFloat) async -> [HeaderSnapshot.TextItem] {
        let snapshot = HeaderSnapshot(row, size: CGSize(width: width, height: 80))
        await snapshot.probe.settleConverged()
        defer { snapshot.probe.tearDown() }
        return snapshot.texts
    }

    /// 192 is the row's width in a 220 pt Pane, the narrowest one.
    @Test(arguments: [192, 212, 250, 280, 400, 700] as [CGFloat])
    func theProcessesTitleRowFitsNarrowPanes(width: CGFloat) async throws {
        var rows = [Self.titleRow(listed: 4_000, total: 5_210, showsAll: true, server: "cameron")]
        for count in [1_093, 12_345] {
            rows += [Self.titleRow(listed: count), Self.titleRow(listed: count, showsAll: true)]
        }
        for row in rows {
            let texts = await titleTexts(row, width: width)
            try #require(texts.count == 3, "\(texts)")
            #expect(texts.allSatisfy { $0.frame.minX >= -0.5 && $0.frame.maxX <= width + 0.5 && !$0.isTruncated }, "\(texts)")
            let label = SystemMetricsFormatting.processScopeButton(showsAll: row.showsAll)
            let button = try #require(texts.max { $0.frame.maxX < $1.frame.maxX })
            #expect(button.characters == label.count && button.lines == 1, "\(texts)")
            #expect(abs(button.frame.maxX - width) <= 1, "\(texts)")
            if width >= 400 {
                let middles = texts.map(\.frame.midY)
                #expect(texts.allSatisfy { $0.lines == 1 } && middles.max()! - middles.min()! < 2, "\(texts)")
            }
        }
    }

    @Test func aShortListHasNoButton() async {
        for (count, texts) in [(9, 2), (10, 2), (11, 3)] {
            #expect(await titleTexts(Self.titleRow(listed: count), width: 400).count == texts, "\(count) processes")
        }
    }

    /// The Pane itself, just under and at the width that shows the PID.
    @Test func thePIDIsLeftOutOfTheTitlesAndAllRowsTogether() async throws {
        #expect(Row.minimumWidthWithPID == 250)
        let threshold = try #require((200...400).map { CGFloat($0) }.first { SystemMetricsPaneView.showsPID(paneWidth: $0) })
        #expect((278...300).contains(threshold))
        let rows = [Self.quiet, Self.denied, Self.wide[3],
                    ProcessRow(pid: 3, name: String(repeating: "long-name-", count: 20), path: nil, cpuPercent: 1, physFootprintBytes: 1_048_576)]
        for (width, perLine) in [(threshold - 1, 3), (threshold, 4)] {
            let content = SystemMetricsPaneContent(source: LocalSystemMetricsSource(
                clock: TestClock(), samplerFactory: { FixedProcessesSampler(processes: rows) }))
            content.setProcessSort(ProcessRowSort(field: .pid, ascending: true))
            content.setUp(visible: true)
            await content.refreshNow()
            let snapshot = HeaderSnapshot(SystemMetricsPaneView(content: content), size: CGSize(width: width, height: 1200))
            defer {
                snapshot.probe.tearDown()
                content.tearDown()
            }
            await snapshot.probe.settleConverged()
            snapshot.probe.forceScrollerStyle(.overlay)
            await snapshot.probe.settleConverged()
            let texts = snapshot.texts
            // Only the list's last column ends 6 pt inside the Pane's padding.
            let lines = texts.filter { abs($0.frame.maxX - (width - 20)) <= 1 }.map { last in
                texts.count { abs($0.frame.midY - last.frame.midY) < 5 }
            }
            #expect(lines == Array(repeating: perLine, count: rows.count + 1), "at \(width): \(texts)")
        }
    }
}

@MainActor
private final class FixedProcessesSampler: SystemMetricsSampling {
    private let processes: [ProcessRow]

    init(processes: [ProcessRow]) {
        self.processes = processes
    }

    func sampleOnce() async -> SystemMetricsSnapshot {
        SystemMetricsSnapshot(
            thermalState: .nominal, smc: .unavailable, cpu: .unavailable, memory: .unavailable, loadAverage: .zero,
            processes: processes, sampledAt: Date())
    }
}
