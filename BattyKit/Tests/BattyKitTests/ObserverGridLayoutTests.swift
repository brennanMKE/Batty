// ObserverGridLayoutTests.swift

@testable import BattyKit
import BelfryProtocol
import CoreGraphics
import Testing

nonisolated struct ObserverGridLayoutTests {
    static let cell = CGSize(width: 8, height: 16)
    static let pane = CGRect(x: 10, y: 20, width: 1000, height: 700)

    /// Ghostty's grid for a view of `size` points: `floor((px − 2·pad) / cell)`.
    static func ghosttyGrid(_ size: CGSize, cell: CGSize, scale: CGFloat) -> (UInt16, UInt16) {
        let pad = ObserverGridLayout.paddingPoints * scale
        let columns = ((size.width * scale).rounded(.down) - 2 * pad) / cell.width
        let rows = ((size.height * scale).rounded(.down) - 2 * pad) / cell.height
        return (UInt16(columns.rounded(.down)), UInt16(rows.rounded(.down)))
    }

    @Test func smallerGridIsCentredInThePane() {
        let frame = ObserverGridLayout.frame(in: Self.pane, grid: TerminalGrid(columns: 80, rows: 24), cellPixels: Self.cell, scale: 1)
        #expect(frame.width < Self.pane.width)
        #expect(frame.height < Self.pane.height)
        #expect(abs(frame.midX - Self.pane.midX) <= 1)
        #expect(abs(frame.midY - Self.pane.midY) <= 1)
        #expect(Self.pane.contains(frame))
    }

    @Test(arguments: [1.0, 2.0, 3.0] as [CGFloat])
    func fittedFrameYieldsExactlyTheGridUnderGhosttyRounding(scale: CGFloat) {
        let cells: [CGSize] = [CGSize(width: 7, height: 15), CGSize(width: 8, height: 17), CGSize(width: 15, height: 31), CGSize(width: 22, height: 47)]
        let grids: [TerminalGrid] = [TerminalGrid(columns: 1, rows: 1), TerminalGrid(columns: 80, rows: 24), TerminalGrid(columns: 133, rows: 41), TerminalGrid(columns: 211, rows: 67)]
        let huge = CGRect(x: 0, y: 0, width: 100_000, height: 100_000)
        for cell in cells {
            for grid in grids {
                let frame = ObserverGridLayout.frame(in: huge, grid: grid, cellPixels: cell, scale: scale)
                let (columns, rows) = Self.ghosttyGrid(frame.size, cell: cell, scale: scale)
                #expect(columns == grid.columns, "cell \(cell) grid \(grid) scale \(scale)")
                #expect(rows == grid.rows, "cell \(cell) grid \(grid) scale \(scale)")
            }
        }
    }

    @Test func largerGridAsksForASmallerFont() throws {
        let next = try #require(ObserverGridLayout.nextFontSize(current: 13, base: 13, grid: TerminalGrid(columns: 200, rows: 60), cellPixels: Self.cell, available: Self.pane.size, scale: 1))
        #expect(next < 13)
        #expect(next.truncatingRemainder(dividingBy: ObserverGridLayout.fontStep) == 0)
    }

    @Test func fontNeverExceedsTheBase() {
        // Lots of room at 8 pt, but the Tab's own size is 10.
        let next = ObserverGridLayout.nextFontSize(current: 8, base: 10, grid: TerminalGrid(columns: 10, rows: 5), cellPixels: Self.cell, available: Self.pane.size, scale: 1)
        #expect(next == 10)
        #expect(ObserverGridLayout.nextFontSize(current: 10, base: 10, grid: TerminalGrid(columns: 10, rows: 5), cellPixels: Self.cell, available: Self.pane.size, scale: 1) == nil)
    }

    @Test func fontStepsDownWhenTheEstimateStillDoesNotFit() {
        // Barely too wide: at least one step down, even from an odd size.
        let grid = TerminalGrid(columns: 125, rows: 10)
        let available = CGSize(width: 1000, height: 700)
        #expect(ObserverGridLayout.nextFontSize(current: 13, base: 13, grid: grid, cellPixels: Self.cell, available: available, scale: 1) == 12.5)
        #expect(ObserverGridLayout.nextFontSize(current: 12.25, base: 13, grid: grid, cellPixels: Self.cell, available: available, scale: 1) == 12)
    }

    @Test func fontStopsAtOnePoint() {
        let huge = TerminalGrid(columns: 5000, rows: 5000)
        #expect(ObserverGridLayout.nextFontSize(current: 2, base: 13, grid: huge, cellPixels: Self.cell, available: Self.pane.size, scale: 1) == 1)
        #expect(ObserverGridLayout.nextFontSize(current: 1, base: 13, grid: huge, cellPixels: Self.cell, available: Self.pane.size, scale: 1) == nil)
    }

    @Test func fontDoesNotGrowWithinOneStep() {
        // Fits with a little room, less than one step's worth.
        let grid = TerminalGrid(columns: 120, rows: 10)
        #expect(ObserverGridLayout.nextFontSize(current: 12, base: 13, grid: grid, cellPixels: Self.cell, available: CGSize(width: 1000, height: 700), scale: 1) == nil)
        // A size seen not to fit caps the growth below it.
        let roomy = TerminalGrid(columns: 10, rows: 5)
        #expect(ObserverGridLayout.nextFontSize(current: 12, base: 13, ceiling: 12.5, grid: roomy, cellPixels: Self.cell, available: Self.pane.size, scale: 1) == nil)
    }

    @Test func frameIsClampedToThePaneWhileTooLarge() {
        let frame = ObserverGridLayout.frame(in: Self.pane, grid: TerminalGrid(columns: 200, rows: 60), cellPixels: Self.cell, scale: 1)
        #expect(frame == Self.pane)
        let wide = ObserverGridLayout.frame(in: Self.pane, grid: TerminalGrid(columns: 200, rows: 10), cellPixels: Self.cell, scale: 1)
        #expect(wide.minX == Self.pane.minX)
        #expect(wide.width == Self.pane.width)
        #expect(wide.height < Self.pane.height)
    }

    @Test func letterboxedOnlyWhenSmallerThanThePane() {
        #expect(!ObserverGridLayout.isLetterboxed(frame: Self.pane, paneRect: Self.pane))
        #expect(ObserverGridLayout.isLetterboxed(frame: Self.pane.insetBy(dx: 10, dy: 0), paneRect: Self.pane))
        #expect(ObserverGridLayout.fits(grid: TerminalGrid(columns: 80, rows: 24), cellPixels: Self.cell, in: Self.pane.size, scale: 1))
        #expect(!ObserverGridLayout.fits(grid: TerminalGrid(columns: 200, rows: 24), cellPixels: Self.cell, in: Self.pane.size, scale: 1))
    }
}
