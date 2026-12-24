// TerminalClickFocusMonitor.swift

import AppKit
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TerminalClickFocusMonitor")

/// Promotes a clicked `AppTerminalView` to its window's first responder
/// before the click reaches it.
///
/// libghostty-spm's `AppTerminalView.mouseDown(with:)` sends the mouse
/// position and button press to its surface but does not call
/// `window.makeFirstResponder(self)`. AppKit does not auto-promote a
/// clicked view to first responder — that is the view's responsibility —
/// so clicking on a sibling pane's terminal forwards the click to that
/// surface while keystrokes continue to flow to the previously focused
/// terminal. This monitor closes that gap by walking the hit-tested view
/// from a local `NSEvent` monitor and promoting the matching terminal
/// when a mouse button goes down.
///
/// The model-level focus follow-up (`tree.focusedPaneID`, the focus-border
/// overlay, etc.) happens here too, synchronously, via
/// `AppStateStore.focusPane(containingTabID:)`. It must NOT be inferred
/// from the terminal's `isFocused` flips downstream: libghostty flips
/// `isFocused` on existing surfaces when a new surface is created (observed
/// in #0230's trace during Cmd-D splits), so an isFocused-driven model
/// write cannot distinguish a real click from surface churn — that
/// ambiguity was the feedback-loop edge behind #0229. This monitor is the
/// single declared writer for the AppKit-initiated focus direction; the
/// model-initiated direction lives in `TerminalSurfaceFocuser`.
///
/// It also withholds a click from the surface when `StuckMouseReportGuard`
/// matches (mouse reporting left on at an idle shell prompt), except for
/// Shift-clicks, which select locally.
///
/// In a non-opaque window it starts the window drag itself for a press on
/// the title strip's empty views (`TitleStripDrag`), since those presses
/// reach the app without moving the window. Opaque windows skip all of it.
@MainActor
public enum TerminalClickFocusMonitor {
    private static var monitor: Any?
    private static var withholdingClick = false

    /// Install the local `NSEvent` monitor. Idempotent: a second call is
    /// a no-op. Lives for the lifetime of the app — there is no
    /// `stop()` because the monitor and the app share a lifetime.
    public static func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { event in
            switch event.type {
            case .leftMouseDown:
                if startTitleStripDragIfNeeded(for: event) { return nil }
                let terminal = promoteFirstResponderIfNeeded(for: event)
                let shiftHeld = event.modifierFlags.contains(.shift)
                withholdingClick = terminal.map {
                    shouldWithholdClick(on: $0, shiftHeld: shiftHeld)
                } ?? false
                return withholdingClick ? nil : event
            case .leftMouseUp:
                defer { withholdingClick = false }
                return withholdingClick ? nil : event
            default:
                return withholdingClick ? nil : event
            }
        }
    }

    /// The press is consumed, so AppKit doesn't get to raise a background
    /// window from it. This does that instead.
    private static func startTitleStripDragIfNeeded(for event: NSEvent) -> Bool {
        guard let window = event.window, !window.isOpaque else { return false }
        guard let rootView = window.contentView?.superview ?? window.contentView,
              let hit = rootView.hitTest(event.locationInWindow) else { return false }
        guard TitleStripDrag.shouldStartDrag(
            hitViewClassName: String(describing: type(of: hit)),
            isWindowOpaque: window.isOpaque,
            clickCount: event.clickCount,
            isInTitleStrip: event.locationInWindow.y >= window.contentLayoutRect.maxY,
            controlOrCommandHeld: !event.modifierFlags.isDisjoint(with: [.control, .command])
        ) else { return false }
        // Cleared first, so a stale value can't swallow a later drag or mouse-up
        // event, whether or not this drag's mouse-up reaches the monitor.
        withholdingClick = false
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        if !NSApp.isActive { NSApp.activate() }
        window.performDrag(with: event)
        return true
    }

    static func shouldWithholdClick(
        on terminal: AppTerminalView,
        shiftHeld: Bool,
        isMouseCaptured: @MainActor (AppTerminalView) -> Bool = { $0.isMouseCaptured },
        foregroundPID: @MainActor (AppTerminalView) -> pid_t? = { TerminalHostStore.shared.foregroundPID(of: $0) },
        process: StuckMouseReportGuard.Process = .live
    ) -> Bool {
        let captured = isMouseCaptured(terminal)
        let withhold = StuckMouseReportGuard.shouldWithholdClick(
            isMouseCaptured: captured,
            foregroundPid: captured ? foregroundPID(terminal) : nil,
            shiftHeld: shiftHeld,
            process: process
        )
        if withhold {
            logger.notice("click withheld: mouse mode left on at an idle shell prompt")
        }
        return withhold
    }

    @discardableResult
    private static func promoteFirstResponderIfNeeded(for event: NSEvent) -> AppTerminalView? {
        guard let window = event.window else { return nil }
        // `NSWindow.contentView?.superview` is the window's frame view,
        // whose coordinate space matches `event.locationInWindow`. Calling
        // `hitTest` on that root view is the canonical pattern for
        // resolving a click point to the deepest matching view, mirroring
        // what `NSWindow.sendEvent` does before dispatching the mouse-down.
        guard let rootView = window.contentView?.superview ?? window.contentView else { return nil }
        guard let hit = rootView.hitTest(event.locationInWindow) else { return nil }
        guard let terminal = appTerminalAncestor(of: hit) else { return nil }
        if window.firstResponder !== terminal {
            window.makeFirstResponder(terminal)
        }
        // Model follow-up even when the terminal was already first
        // responder — the model can lag AppKit (e.g. focus moved by a
        // means the model never saw), and a click is an unambiguous
        // statement of which pane the user wants selected.
        guard let tabID = TerminalHostStore.shared.tabID(for: terminal) else { return terminal }
        logger.debug("click-focus: tab=\(tabID, privacy: .public)")
        AppStateStore.shared.focusPane(containingTabID: tabID)
        return terminal
    }

    private static func appTerminalAncestor(of view: NSView) -> AppTerminalView? {
        var current: NSView? = view
        while let v = current {
            if let terminal = v as? AppTerminalView { return terminal }
            current = v.superview
        }
        return nil
    }
}
