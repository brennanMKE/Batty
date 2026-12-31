// OffscreenTestWindow.swift

import AppKit
import Testing

/// A test window that can't put itself or a sheet where the user can see it.
/// Unit tests run on the host Mac while the user works, and a sheet begun on a
/// window that was never ordered in can surface as a free-standing window over
/// the user's frontmost app (#0762).
///
/// `beginSheet` and `beginCriticalSheet` record the sheet without calling
/// `super`, and `endSheet` removes it and runs its completion handler, so a
/// SwiftUI presentation still sees its sheet open and close. Ordering the
/// window in records an `Issue` unless it goes through `orderInOffscreen()`.
@MainActor
class OffscreenTestWindow: NSWindow {
    struct InterceptedSheet {
        let sheet: NSWindow
        let completionHandler: ((NSApplication.ModalResponse) -> Void)?
    }

    private(set) var interceptedSheets: [InterceptedSheet] = []
    private var allowsOffscreenOrdering = false

    override func beginSheet(
        _ sheetWindow: NSWindow,
        completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil
    ) {
        interceptedSheets.append(InterceptedSheet(sheet: sheetWindow, completionHandler: handler))
    }

    override func beginCriticalSheet(
        _ sheetWindow: NSWindow,
        completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil
    ) {
        interceptedSheets.append(InterceptedSheet(sheet: sheetWindow, completionHandler: handler))
    }

    override func endSheet(_ sheetWindow: NSWindow) {
        endSheet(sheetWindow, returnCode: .stop)
    }

    override func endSheet(_ sheetWindow: NSWindow, returnCode: NSApplication.ModalResponse) {
        guard let index = interceptedSheets.firstIndex(where: { $0.sheet === sheetWindow }) else { return }
        let record = interceptedSheets.remove(at: index)
        record.completionHandler?(returnCode)
    }

    override func orderFront(_ sender: Any?) {
        guard allowsOffscreenOrdering else { return refuseOrdering("orderFront") }
        super.orderFront(sender)
    }

    /// Runs in place of `makeKeyAndOrderFront`, which is refused without it.
    var onMakeKeyAndOrderFront: (() -> Void)?

    override func makeKeyAndOrderFront(_ sender: Any?) {
        if let onMakeKeyAndOrderFront { return onMakeKeyAndOrderFront() }
        guard allowsOffscreenOrdering else { return refuseOrdering("makeKeyAndOrderFront") }
        super.makeKeyAndOrderFront(sender)
    }

    override func orderFrontRegardless() {
        guard allowsOffscreenOrdering else { return refuseOrdering("orderFrontRegardless") }
        super.orderFrontRegardless()
    }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        guard place == .out || allowsOffscreenOrdering else { return refuseOrdering("order(\(place.rawValue))") }
        super.order(place, relativeTo: otherWin)
    }

    /// AppKit would otherwise pull an ordered-in titled window back onto a screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Orders the window in, for a test that needs a window AppKit treats as
    /// on screen (a popover anchor), with its frame left of every display.
    func orderInOffscreen() {
        let screensUnion = NSScreen.screens.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        let minX = screensUnion.isNull ? 0 : screensUnion.minX
        setFrameOrigin(CGPoint(x: minX - 10_000 - frame.width, y: 0))
        allowsOffscreenOrdering = true
        defer { allowsOffscreenOrdering = false }
        super.orderFrontRegardless()
    }

    private func refuseOrdering(_ call: String) {
        Issue.record("test window ordered on screen: \(call) on \(NSStringFromClass(type(of: self)))")
    }
}

/// Checks that no window of the test process is where the user can see it.
@MainActor
enum ScreenSentinel {
    /// Visible, non-transparent windows whose frame meets some display. Empty
    /// on a host with no screens.
    static func windowsOnScreen() -> [NSWindow] {
        let screens = NSScreen.screens.map(\.frame)
        return NSApplication.shared.windows.filter { window in
            window.isVisible && window.alphaValue > 0 && screens.contains { $0.intersects(window.frame) }
        }
    }

    static func expectNothingOnScreen(sourceLocation: SourceLocation = #_sourceLocation) {
        for window in windowsOnScreen() {
            Issue.record(
                "window on screen during a unit test: \(NSStringFromClass(type(of: window))) title=\"\(window.title)\" frame=\(window.frame)",
                sourceLocation: sourceLocation
            )
        }
    }
}
