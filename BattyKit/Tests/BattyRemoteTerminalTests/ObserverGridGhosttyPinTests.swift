// ObserverGridGhosttyPinTests.swift

import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import GhosttyTerminal
import Testing

/// Pins `ObserverGridLayout`'s padding and rounding against the real
/// libghostty: a view at the fitted frame gets exactly the target grid.
@MainActor
@Suite(.serialized)
struct ObserverGridGhosttyPinTests {
    @Test func ghosttyHoldsTheTargetGridAtTheFittedFrame() async throws {
        let start = NSRect(x: 0, y: 0, width: 900, height: 600)
        let view = AppTerminalView(frame: start)
        let state = TerminalViewState(controller: TerminalController())
        view.delegate = state
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(InMemoryTerminalSession(write: { _ in }, resize: { _ in })))
        view.controller = state.controller
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 1200), styleMask: [.borderless], backing: .buffered, defer: true)
        let host = NSView(frame: window.contentLayoutRect)
        window.contentView = host
        host.addSubview(view)
        defer {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }

        await awaitTerminalStatePublish(maxTurns: 200) { state.surfaceSize != nil }
        let metrics = try #require(state.surfaceSize, "no surface in the unit host")
        let scale = window.backingScaleFactor
        let cell = CGSize(width: CGFloat(metrics.cellWidthPixels), height: CGFloat(metrics.cellHeightPixels))

        for target in [TerminalGrid(columns: 80, rows: 24), TerminalGrid(columns: 57, rows: 19), TerminalGrid(columns: 101, rows: 33)] {
            view.frame = ObserverGridLayout.frame(in: host.bounds, grid: target, cellPixels: cell, scale: scale)
            await awaitTerminalStatePublish(maxTurns: 200) {
                state.surfaceSize?.columns == target.columns && state.surfaceSize?.rows == target.rows
            }
            #expect(state.surfaceSize?.columns == target.columns, "target \(target) cell \(cell) scale \(scale)")
            #expect(state.surfaceSize?.rows == target.rows, "target \(target) cell \(cell) scale \(scale)")
        }
    }
}
