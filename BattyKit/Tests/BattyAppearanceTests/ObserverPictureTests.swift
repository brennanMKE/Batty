// ObserverPictureTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import SwiftUI
import Testing

/// What the user sees of a remote Tab, by pixel (`TerminalPictureFixture`).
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

    typealias Look = TerminalPictureFixture.Look

    private final class Fixture {
        let channel = FakeRemoteChannel()
        let clock = TestClock()
        private(set) var events: (@Sendable (GatewayStreamEvent) -> Void)?
        let tab: TabRuntime
        private let pictures: TerminalPictureFixture
        var probe: LayoutConvergenceProbe { pictures.probe }

        init(role: TerminalRole, look: Look) throws {
            var spec = RemoteTabSpec(server: RemoteTerminalBridgeFixtures.server, request: .attach(terminalID: "t1", role: role))
            spec.channel = channel
            spec.clock = clock
            var added: TabRuntime?
            pictures = try TerminalPictureFixture(look: look, size: CGSize(width: 1600, height: 900)) { _, session in
                added = try #require(session.focusedTerminalPane).addRemoteTab(spec)
            }
            tab = try #require(added)
        }

        func tearDown() { pictures.tearDown() }

        /// Answers the Tab's next attach as Belfry does, for a terminal that
        /// was created without a client: its grid has no pixel size.
        func answer(as role: TerminalRole) async throws {
            // The surface starts, and sends the size that the attach waits for, in layout.
            await probe.pump { !channel.opens.buffered.isEmpty }
            let open = try #require(await channel.opens.next())
            #expect(open.role == role)
            events = open.events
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

        func color(at point: (CGRect) -> CGPoint) throws -> NSColor {
            try pictures.fill(tab)
            return try pictures.picture().color(at: point(try pictures.frame(of: tab)))
        }

        func text() -> [String] {
            guard case .success(let read) = tab.readOutput(tail: 24) else { return [] }
            return read.lines
        }

        /// The colors in the middle of the terminal, and in its Pane left of a letterboxed one.
        func picture() throws -> (terminal: NSColor, margin: NSColor) {
            let view = try #require(tab.terminalNSView), host = try #require(view.superview)
            let pane = probe.root.convert(try #require(TerminalHostStore.shared.reportedFrame(forTabID: tab.id)), from: host)
            #expect(!view.isHidden)
            #expect(view.frame.width > 100 && view.frame.height > 100)
            try pictures.fill(tab)
            let terminal = try pictures.frame(of: tab), picture = try pictures.picture()
            return (try picture.color(at: CGPoint(x: terminal.midX, y: terminal.midY)), try picture.color(at: CGPoint(x: pane.minX + 4, y: pane.midY)))
        }
    }

    private static func isRed(_ color: NSColor) -> Bool { color.isLike(TerminalPictureFixture.red) }

    private func expectObserverShows(_ fixture: Fixture, _ look: Look) throws {
        let picture = try fixture.picture()
        #expect(Self.isRed(picture.terminal), "something covers the terminal: \(picture.terminal)")
        switch look {
        case .theme: #expect(picture.margin.isLike(NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)), "\(picture.margin)")
        case .noTheme, .seeThrough: #expect(picture.margin.isClear, "\(picture.margin)")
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

    /// The last screen stays in sight, at half strength, below the line that
    /// says why, and is whole again when the terminal is back.
    @Test func aLostConnectionDimsTheScreenAndCoversNothing() async throws {
        let fixture = try Fixture(role: .controller, look: .theme)
        defer { fixture.tearDown() }
        try await fixture.answer(as: .controller)
        #expect(Self.isRed(try fixture.color { CGPoint(x: $0.midX, y: $0.midY) }))
        fixture.channel.reply(RemoteTerminalBridgeFixtures.listing([RemoteTerminalBridgeFixtures.info()]))
        let send = try #require(fixture.events)
        send(.ended(.failed(.transport(domain: NSURLErrorDomain, code: -1005, message: "lost")), terminal: nil))
        // The next attempt, and the strip.
        #expect(await fixture.clock.waitForSleepers(2))
        await fixture.clock.advance(by: RemoteTabModel.stripDelay)
        // Not until the window is settled: the chip's symbol turns all the time.
        await fixture.probe.pump { fixture.tab.remote?.stripText != nil && fixture.tab.terminalNSView?.alphaValue != 1 }
        /// The terminal's red over the Theme's blue.
        let half = NSColor(srgbRed: 0.5, green: 0, blue: 0.5, alpha: 1)
        for y in [2.0, 20] {
            let color = try fixture.color { CGPoint(x: $0.midX, y: $0.minY + y) }
            #expect(color.isLike(half), "\(y) pt below the strip: \(color)")
        }
        let strip = try fixture.color { CGPoint(x: $0.midX, y: $0.minY - 4) }
        #expect(strip.isLike(NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)), "no strip above the terminal: \(strip)")
        try await fixture.answer(as: .controller)
        #expect(Self.isRed(try fixture.color { CGPoint(x: $0.midX, y: $0.midY) }))
    }
}
