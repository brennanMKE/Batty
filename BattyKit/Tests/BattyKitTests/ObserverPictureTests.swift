// ObserverPictureTests.swift

import AppKit
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import SwiftUI
import Testing

/// What the user sees of a remote Tab, by pixel: the production
/// `SessionDetailView`, drawn into a bitmap, with a flat color where the
/// terminal draws. A test that reads the terminal's text passes even while
/// something covers the terminal.
@MainActor
@Suite(.serialized)
struct ObserverPictureTests {
    nonisolated static let grid = TerminalGrid(columns: 80, rows: 24)

    /// What a full-screen program prints: the alternate screen and one full
    /// draw, then only small changes.
    nonisolated static let program: Data = {
        var text = "\u{1B}[?1049h\u{1B}[2J\u{1B}[H"
        for row in 1 ... 24 { text += "\u{1B}[\(row);1Hrow \(row) of the screen" }
        for step in 0 ..< 2000 { text += "\u{1B}[?25l\u{1B}[H\u{1B}[2;40Hstep \(step)\u{1B}[H\u{1B}[?25h" }
        return Data(text.utf8)
    }()

    enum Look: CaseIterable, CustomTestStringConvertible {
        case theme, noTheme, seeThrough

        var testDescription: String {
            switch self {
            case .theme: "a Theme"
            case .noTheme: "no Theme"
            case .seeThrough: "a see-through window"
            }
        }

        var palette: ChromePalette {
            self == .noTheme ? .default : ChromePalette(
                windowBackground: Color(red: 0, green: 0, blue: 1), chromeBackground: .gray, chromeForeground: .white, chromeMutedForeground: .white,
                accent: .white, divider: .gray, tabActiveFill: .gray, tabInactiveFill: .gray, tabActiveStroke: .gray, tabInactiveStroke: .gray,
                sidebarSelectionTint: .gray)
        }
    }

    /// Drawn where the terminal is; a Metal layer isn't in the bitmap.
    private final class StandIn: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
            bounds.fill()
        }
    }

    private final class Fixture {
        let channel = FakeRemoteChannel()
        let windowRuntime: WindowRuntime
        let tab: TabRuntime
        let probe: LayoutConvergenceProbe
        private let store = AppStateStore()
        private let standIn = StandIn()

        init(role: TerminalRole, look: Look) throws {
            let (store, windowRuntime) = (store, store.windows[0])
            self.windowRuntime = windowRuntime
            let pane = try #require(windowRuntime.sessions[0].focusedTerminalPane)
            var spec = RemoteTabSpec(server: RemoteTerminalBridgeTests.server, request: .attach(terminalID: "t1", role: role))
            spec.channel = channel
            spec.clock = TestClock()
            tab = try #require(pane.addRemoteTab(spec))
            probe = LayoutConvergenceProbe(
                NavigationSplitView {
                    Color.clear
                } detail: {
                    SessionDetailView(store: store, windowRuntime: windowRuntime)
                }
                .environment(\.themeChrome, ThemeChrome(palette: look.palette))
                .environment(\.windowIsSeeThrough, look == .seeThrough)
                .environment(\.appStateStore, store),
                size: CGSize(width: 1600, height: 900), styleMask: SessionDetailFixture.titledStyle)
        }

        func tearDown() {
            standIn.removeFromSuperview()
            for tab in windowRuntime.sessions.flatMap(\.tree.allPanes).flatMap(\.tabs) {
                TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
            }
            TerminalHostStore.shared.releaseHost(forWindowID: windowRuntime.id)
            probe.tearDown()
        }

        /// Answers the Tab's next attach as Belfry does, for a terminal that
        /// was created without a client: its grid has no pixel size.
        func answer(as role: TerminalRole) async throws {
            // The surface starts, and sends the size that the attach waits for, in layout.
            await probe.pump { !channel.opens.buffered.isEmpty }
            let open = try #require(await channel.opens.next())
            #expect(open.role == role)
            let program = ObserverPictureTests.program
            open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: UInt64(program.count), truncated: false, droppedBytes: 0))))
            open.events(.frame(.geometry(ObserverPictureTests.grid)))
            open.events(.frame(.replay(program)))
            open.events(.frame(.replayEnd))
            open.events(.frame(.geometry(ObserverPictureTests.grid)))
            let observes = role == .observer
            await probe.pump {
                guard tab.remote?.connection == .live(role), (tab.remote?.observedGrid != nil) == observes else { return false }
                guard let size = tab.terminal.surfaceSize else { return false }
                return (size.columns == 80 && size.rows == 24) == observes
            }
        }

        func text() -> [String] {
            guard case .success(let read) = tab.readOutput(tail: 24) else { return [] }
            return read.lines
        }

        /// The colors in the middle of the terminal, and in its Pane left of a letterboxed one.
        func picture() throws -> (terminal: NSColor, margin: NSColor) {
            let view = try #require(tab.terminalNSView)
            let host = try #require(view.superview)
            let pane = try #require(TerminalHostStore.shared.reportedFrame(forTabID: tab.id))
            #expect(!view.isHidden)
            #expect(view.frame.width > 100 && view.frame.height > 100)
            standIn.frame = view.frame
            host.addSubview(standIn, positioned: .above, relativeTo: view)
            let root = probe.root
            let bitmap = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            func color(at point: CGPoint) throws -> NSColor {
                let inRoot = root.convert(point, from: host)
                let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
                let y = root.isFlipped ? inRoot.y : root.bounds.height - inRoot.y
                return try #require(bitmap.colorAt(x: Int(inRoot.x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            }
            return (try color(at: CGPoint(x: view.frame.midX, y: view.frame.midY)), try color(at: CGPoint(x: pane.minX + 4, y: pane.midY)))
        }
    }

    private static func isRed(_ color: NSColor) -> Bool {
        color.alphaComponent > 0.9 && color.redComponent > 0.8 && color.greenComponent < 0.3 && color.blueComponent < 0.3
    }

    private static func isBlue(_ color: NSColor) -> Bool {
        color.alphaComponent > 0.9 && color.blueComponent > 0.8 && color.redComponent < 0.3 && color.greenComponent < 0.3
    }

    private func expectObserverShows(_ fixture: Fixture, _ look: Look) throws {
        let picture = try fixture.picture()
        #expect(Self.isRed(picture.terminal), "something covers the terminal: \(picture.terminal)")
        switch look {
        case .theme: #expect(Self.isBlue(picture.margin), "\(picture.margin)")
        case .noTheme, .seeThrough: #expect(picture.margin.alphaComponent < 0.1, "\(picture.margin)")
        }
    }

    /// Created on the server with nobody attached, and never controlled.
    @Test(arguments: Look.allCases)
    func anObservedTerminalIsSeen(look: Look) async throws {
        let fixture = try Fixture(role: .observer, look: look)
        defer { fixture.tearDown() }
        try await fixture.answer(as: .observer)
        await fixture.probe.pump { fixture.text().contains { $0.contains("step 1999") } }
        #expect(fixture.text().filter { $0.contains("of the screen") }.count == 24)
        try expectObserverShows(fixture, look)
    }

    @Test(arguments: Look.allCases)
    func observeOnlyAndTakeControlKeepTheTerminalInSight(look: Look) async throws {
        let fixture = try Fixture(role: .controller, look: look)
        defer { fixture.tearDown() }
        try await fixture.answer(as: .controller)
        #expect(Self.isRed(try fixture.picture().terminal))
        let bridge = try #require(fixture.tab.remoteBridge)
        bridge.observeOnly()
        try await fixture.answer(as: .observer)
        try expectObserverShows(fixture, look)
        bridge.takeControl()
        try await fixture.answer(as: .controller)
        #expect(Self.isRed(try fixture.picture().terminal))
    }
}
