// SessionSidebarOutlineLayoutTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// #0627: the `NSOutlineView` Sidebar draws its chevron, indentation, insets
/// and selected title as the pre-#0619 `List(.sidebar)` did, measured there.
@MainActor
struct SessionSidebarOutlineLayoutTests {

    private struct Extent {
        let minX: CGFloat
        let maxX: CGFloat
        let minY: CGFloat
        let maxY: CGFloat
    }

    /// Drawn extent in points (top-down y), from pixels with alpha > 0.3.
    private func inkExtent(of view: NSView) -> Extent? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / max(view.bounds.width, 1)
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.3 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard minX <= maxX else { return nil }
        return Extent(
            minX: CGFloat(minX) / scale,
            maxX: CGFloat(maxX + 1) / scale,
            minY: CGFloat(minY) / scale,
            maxY: CGFloat(maxY + 1) / scale
        )
    }

    private func settledOutline(_ fixture: SessionDetailFixture) async throws -> SessionSidebarOutlineView {
        for session in fixture.windowRuntime.sessions {
            session.title = "Session 1"
            session.isPaneListExpanded = true
        }
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        await fixture.probe.pump(until: { sessionCellsMatchSelection(outline) })
        return outline
    }

    /// Every Session row's view and cell agree with the outline's selection,
    /// and no cell has layout pending.
    private func sessionCellsMatchSelection(_ outline: NSOutlineView) -> Bool {
        sessionRows(outline).allSatisfy { row in
            guard let rowView = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarOutlineRowView,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellHostingView
            else { return false }
            return rowView.isSelected == (row == outline.selectedRow)
                && cell.selected == rowView.isSelected
                && !cell.needsLayout && !cell.needsUpdateConstraints
        }
    }

    /// Lays the cell out first, so the bitmap shows its current state.
    /// Records nothing, for use inside a pump condition.
    private func measuredWidth(_ outline: NSOutlineView, row: Int) -> CGFloat? {
        guard let view = outline.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let extent = inkExtent(of: view) else { return nil }
        return extent.maxX - extent.minX
    }

    private func inkWidth(_ outline: NSOutlineView, row: Int) throws -> CGFloat {
        try #require(measuredWidth(outline, row: row), "no drawn extent in row \(row)")
    }

    private func sessionRows(_ outline: NSOutlineView) -> [Int] {
        (0..<outline.numberOfRows).filter { outline.item(atRow: $0) is SessionRuntime }
    }

    private func paneRows(_ outline: NSOutlineView) -> [Int] {
        (0..<outline.numberOfRows).filter { outline.item(atRow: $0) is PaneRuntime }
    }

    private func cell(_ outline: NSOutlineView, row: Int) throws -> NSView {
        try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: false))
    }

    private func referenceWidth(_ view: some View) -> CGFloat {
        let host = NSHostingView(rootView: view.fixedSize().padding(4))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard let extent = inkExtent(of: host) else { return 0 }
        return extent.maxX - extent.minX
    }

    @Test func outlineMetricsMatchPre0619List() async throws {
        let fixture = SessionDetailFixture.standard()
        defer { fixture.tearDown() }
        let outline = try await settledOutline(fixture)
        #expect(outline.indentationPerLevel == 12)
        #expect(outline.rowHeight == 32)
        #expect(outline.rowSizeStyle == .medium)
        #expect(outline.intercellSpacing == NSSize(width: 3, height: 0))
        for row in 0..<outline.numberOfRows {
            #expect(outline.rect(ofRow: row).height == 32)
        }
    }

    @Test func disclosureChevronIsVerticallyCentredOnSessionRows() async throws {
        let fixture = SessionDetailFixture.standard()
        defer { fixture.tearDown() }
        let outline = try await settledOutline(fixture)
        let rows = sessionRows(outline)
        #expect(!rows.isEmpty)
        for row in rows {
            let outlineCell = outline.frameOfOutlineCell(atRow: row)
            #expect(outlineCell.minX == 12)
            #expect(outlineCell.width == 13)
            #expect(outlineCell.midY == outline.rect(ofRow: row).midY)

            let rowView = try #require(outline.rowView(atRow: row, makeIfNecessary: false))
            let button = try #require(rowView.subviews.first {
                $0.identifier == NSOutlineView.disclosureButtonIdentifier
            })
            #expect(button.frame == NSRect(x: 12, y: 0, width: 13, height: 32))
            let image = try #require(button.subviews.first)
            #expect(abs(image.frame.midY - button.bounds.midY) <= 0.5,
                    "chevron image at \(image.frame) in \(button.bounds)")
            #expect(abs(try cell(outline, row: row).firstBaselineOffsetFromTop - 20.92) <= 0.5)
        }
    }

    @Test func paneCellsIndentAndInsetLikePre0619List() async throws {
        let fixture = SessionDetailFixture.standard()
        defer { fixture.tearDown() }
        let outline = try await settledOutline(fixture)
        let sessionMinX = outline.frameOfCell(atColumn: 0, row: try #require(sessionRows(outline).first)).minX
        let panes = paneRows(outline)
        #expect(!panes.isEmpty)
        for row in panes {
            let frame = outline.frameOfCell(atColumn: 0, row: row)
            #expect(frame.minX == sessionMinX + 12)
            let extent = try #require(inkExtent(of: try cell(outline, row: row)))
            #expect(abs(extent.minX - 12) <= 1, "pane content starts at \(extent.minX)")
            #expect(extent.maxX <= frame.width - 8 + 0.5, "pane content ends at \(extent.maxX) of \(frame.width)")
        }
    }

    @Test func sessionCellContentStartsAtPre0619Inset() async throws {
        let fixture = SessionDetailFixture.standard()
        defer { fixture.tearDown() }
        let outline = try await settledOutline(fixture)
        let row = try #require(sessionRows(outline).first { outline.selectedRow != $0 })
        let extent = try #require(inkExtent(of: try cell(outline, row: row)))
        #expect(abs(extent.minX - 8) <= 0.5, "session content starts at \(extent.minX)")
    }

    @Test func selectedSessionTitleIsBold() async throws {
        let fixture = SessionDetailFixture.standard()
        defer { fixture.tearDown() }
        let outline = try await settledOutline(fixture)
        let boldGain = referenceWidth(Text(verbatim: "Session 1").bold())
            - referenceWidth(Text(verbatim: "Session 1"))
        #expect(boldGain >= 1)

        func widths() throws -> (selected: CGFloat, unselected: CGFloat) {
            let rows = sessionRows(outline)
            let selected = try #require(rows.first { $0 == outline.selectedRow })
            let unselected = try #require(rows.first { $0 != outline.selectedRow })
            return (try inkWidth(outline, row: selected), try inkWidth(outline, row: unselected))
        }

        let before = try widths()
        #expect(abs((before.selected - before.unselected) - boldGain) <= 1,
                "selected \(before.selected), unselected \(before.unselected), bold gain \(boldGain)")

        let firstSelected = outline.selectedRow
        fixture.windowRuntime.selectSession(at: 1)
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        await fixture.probe.pump(until: {
            outline.selectedRow != firstSelected && sessionCellsMatchSelection(outline)
        })
        // The cells' state is current once the pump above returns; their
        // drawn weight can lag behind it, so wait until each draws its own.
        await fixture.probe.pump(until: {
            guard outline.selectedRow != firstSelected, sessionCellsMatchSelection(outline),
                  let selected = measuredWidth(outline, row: outline.selectedRow),
                  let old = measuredWidth(outline, row: firstSelected)
            else { return false }
            return abs(selected - before.selected) <= 1 && abs(old - before.unselected) <= 1
        })
        #expect(outline.selectedRow != firstSelected)
        let selectedWidth = try inkWidth(outline, row: outline.selectedRow)
        let oldWidth = try inkWidth(outline, row: firstSelected)
        #expect(abs((selectedWidth - oldWidth) - boldGain) <= 1,
                "selected \(selectedWidth), old \(oldWidth), bold gain \(boldGain)")
    }
}
