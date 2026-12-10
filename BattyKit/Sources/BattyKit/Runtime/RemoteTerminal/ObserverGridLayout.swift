// ObserverGridLayout.swift

import BelfryProtocol
import CoreGraphics

/// Where an observer remote Tab's terminal view goes so that libghostty
/// derives exactly the controller's grid from its frame, and which font
/// size makes that grid fit the Pane. Pure; the host store applies it.
///
/// Ghostty's grid is `floor((pixels − 2 × padding) / cell)` per axis, with
/// the leftover going right and bottom (`window-padding-balance = false`).
nonisolated enum ObserverGridLayout {
    /// Ghostty's default `window-padding-x`/`-y`, in points. Batty sets
    /// neither, so this is what every surface uses.
    static let paddingPoints: CGFloat = 2
    /// Font steps, in points.
    static let fontStep: Float = 0.5
    /// Ghostty's smallest font size.
    static let minimumFont: Float = 1

    /// Pixels a view needs along one axis to hold `cells` cells of `cell`
    /// pixels. Half a cell of slack makes Ghostty's floor land on `cells`
    /// despite rounding the frame to whole pixels.
    static func neededPixels(cells: UInt16, cell: CGFloat, scale: CGFloat) -> CGFloat {
        CGFloat(cells) * cell + 2 * paddingPoints * scale + cell / 2
    }

    static func neededSize(grid: TerminalGrid, cellPixels: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: neededPixels(cells: grid.columns, cell: cellPixels.width, scale: scale).rounded(.up) / scale,
               height: neededPixels(cells: grid.rows, cell: cellPixels.height, scale: scale).rounded(.up) / scale)
    }

    /// The grid's frame centred in `paneRect`, or clamped to it (top-left
    /// anchored, in the host's flipped space) along an axis it overflows.
    static func frame(in paneRect: CGRect, grid: TerminalGrid, cellPixels: CGSize, scale: CGFloat) -> CGRect {
        let needed = neededSize(grid: grid, cellPixels: cellPixels, scale: scale)
        let width = min(needed.width, paneRect.width)
        let height = min(needed.height, paneRect.height)
        let x = paneRect.minX + ((paneRect.width - width) / 2 * scale).rounded(.down) / scale
        let y = paneRect.minY + ((paneRect.height - height) / 2 * scale).rounded(.down) / scale
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func fits(grid: TerminalGrid, cellPixels: CGSize, in available: CGSize, scale: CGFloat) -> Bool {
        let needed = neededSize(grid: grid, cellPixels: cellPixels, scale: scale)
        return needed.width <= available.width && needed.height <= available.height
    }

    /// True when `frame` leaves some of `paneRect` uncovered.
    static func isLetterboxed(frame: CGRect, paneRect: CGRect) -> Bool {
        frame.width < paneRect.width || frame.height < paneRect.height
    }

    /// The font that should make `grid` fit `available` next, or nil when
    /// the current one should stay. Never above `base`, never below 1 pt,
    /// and never at or above `ceiling`, a size already seen not to fit.
    /// Grows only by at least one step, so it can't oscillate.
    static func nextFontSize(current: Float, base: Float, ceiling: Float? = nil, grid: TerminalGrid, cellPixels: CGSize, available: CGSize, scale: CGFloat) -> Float? {
        guard current > 0, cellPixels.width > 0, cellPixels.height > 0, available.width > 0, available.height > 0 else { return nil }
        let needed = neededSize(grid: grid, cellPixels: cellPixels, scale: scale)
        let ratio = Float(min(available.width / needed.width, available.height / needed.height))
        let upper = min(base, ceiling.map { $0 - fontStep } ?? base)
        if ratio < 1 {
            guard current > minimumFont else { return nil }
            var next = floorToStep(current * ratio)
            if next >= current { next = current - fontStep }
            return max(minimumFont, min(next, upper))
        }
        guard current < upper, ratio >= (current + fontStep) / current else { return nil }
        let next = min(upper, floorToStep(current * ratio))
        return next > current ? next : nil
    }

    private static func floorToStep(_ value: Float) -> Float {
        (value / fontStep).rounded(.down) * fontStep
    }
}
