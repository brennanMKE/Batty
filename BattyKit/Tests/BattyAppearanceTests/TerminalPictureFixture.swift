// TerminalPictureFixture.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The production `SessionDetailView` in a window that is never shown, with a
/// flat color where each terminal draws: a Metal layer isn't in the picture. A
/// test that reads the terminal's text passes even while something covers the
/// terminal; these compare the pixels.
@MainActor
final class TerminalPictureFixture {
    enum Look: CaseIterable, CustomTestStringConvertible {
        case theme, noTheme, seeThrough

        var testDescription: String {
            switch self {
            case .theme: "a Theme"
            case .noTheme: "no Theme"
            case .seeThrough: "a see-through window"
            }
        }

        /// The window is blue, the chrome yellow and the accent green.
        var palette: ChromePalette {
            self == .noTheme ? .default : ChromePalette(
                windowBackground: Color(red: 0, green: 0, blue: 1), chromeBackground: Color(red: 1, green: 1, blue: 0),
                chromeForeground: .black, chromeMutedForeground: .black, accent: Color(red: 0, green: 1, blue: 0), divider: .gray,
                tabActiveFill: .gray, tabInactiveFill: .gray, tabActiveStroke: .gray, tabInactiveStroke: .gray, sidebarSelectionTint: .gray)
        }
    }

    /// Drawn where a terminal is. A subview of the terminal's own view, so it
    /// is hidden, moved and dimmed with it.
    private final class StandIn: NSView {
        let color: NSColor

        init(color: NSColor) {
            self.color = color
            super.init(frame: .zero)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { layer?.backgroundColor = color.cgColor }
    }

    static let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    static let magenta = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)

    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let probe: LayoutConvergenceProbe
    private let testDefaults = TestDefaults()
    private var standIns: [UUID: StandIn] = [:]
    private var below: StandIn?

    enum Animations {
        case asInTheApp
        /// An animated change stays at its start.
        case standStill
        /// A Pane that goes is gone at once. With its animation, how long it
        /// still reports its place depends on the Mac's load.
        case none
    }

    /// Hosts the window after `arrange` has built its Panes and Tabs.
    init(
        look: Look, size: CGSize = CGSize(width: 900, height: 500), animations: Animations = .asInTheApp,
        arrange: (AppStateStore, SessionRuntime) throws -> Void = { _, _ in }
    ) throws {
        let store = AppStateStore(preferences: testDefaults.defaults), windowRuntime = store.windows[0]
        try arrange(store, windowRuntime.sessions[0])
        (self.store, self.windowRuntime) = (store, windowRuntime)
        probe = LayoutConvergenceProbe(
            NavigationSplitView {
                Color.clear
            } detail: {
                SessionDetailView(store: store, windowRuntime: windowRuntime)
            }
            .environment(\.themeChrome, ThemeChrome(palette: look.palette))
            .environment(\.windowIsSeeThrough, look == .seeThrough)
            .environment(\.appStateStore, store)
            .transaction { transaction in
                switch animations {
                case .asInTheApp: break
                case .standStill: if transaction.animation != nil { transaction.animation = .linear(duration: 1_000_000) }
                case .none: transaction.disablesAnimations = true; transaction.animation = nil
                }
            },
            size: size, styleMask: SessionDetailFixture.titledStyle)
    }

    func tearDown() {
        for standIn in standIns.values { standIn.removeFromSuperview() }
        below?.removeFromSuperview()
        for pane in windowRuntime.sessions.flatMap(\.tree.allPanes) {
            for tab in pane.tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
            pane.content?.tearDown()
        }
        TerminalHostStore.shared.releaseHost(forWindowID: windowRuntime.id)
        probe.tearDown()
        testDefaults.tearDown()
    }

    /// Until every Tab in `tabs` has a view as large as a terminal.
    func waitForTerminals(_ tabs: [TabRuntime], sourceLocation: SourceLocation = #_sourceLocation) async {
        await probe.pump(until: { tabs.allSatisfy { ($0.terminalNSView?.frame.width ?? 0) > 100 } }, sourceLocation: sourceLocation)
    }

    /// Fills the place of `tab`'s terminal with `color`.
    func fill(_ tab: TabRuntime, with color: NSColor = red) throws {
        let view = try #require(tab.terminalNSView)
        let standIn = StandIn(color: color)
        standIns.updateValue(standIn, forKey: tab.id)?.removeFromSuperview()
        view.addSubview(standIn)
    }

    /// Nothing is drawn any more in the place of `tab`'s terminal.
    func takeAway(_ tab: TabRuntime) throws {
        standIns.removeValue(forKey: tab.id)?.removeFromSuperview()
        try #require(tab.terminalNSView).alphaValue = 0
    }

    /// Fills everything behind the terminals of the window.
    func fillBelow(with color: NSColor) throws {
        let host = try #require(windowRuntime.sessions[0].tree.allPanes.flatMap(\.tabs).lazy.compactMap(\.terminalNSView?.superview).first)
        let standIn = StandIn(color: color)
        standIn.frame = host.bounds
        host.addSubview(standIn, positioned: .below, relativeTo: nil)
        below = standIn
    }

    /// The terminal's rectangle, from the top left of what `picture()` shows.
    func frame(of tab: TabRuntime) throws -> CGRect {
        let view = try #require(tab.terminalNSView)
        return probe.root.convert(view.bounds, from: view)
    }

    func picture() throws -> ProbePicture {
        for standIn in standIns.values { standIn.frame = standIn.superview?.bounds ?? .zero }
        for standIn in standIns.values { standIn.display() }
        below?.display()
        return try ProbePicture(probe.root)
    }
}

extension NSColor {
    /// Opaque and close to `other`, which is far from the other colors of a fixture.
    func isLike(_ other: NSColor) -> Bool { distance(to: other) < 0.25 }
    var isClear: Bool { alphaComponent < 0.1 }
}
