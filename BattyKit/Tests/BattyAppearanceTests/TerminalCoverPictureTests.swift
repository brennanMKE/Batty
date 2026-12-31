// TerminalCoverPictureTests.swift

import AppKit
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// What lies over and under an ordinary terminal, by pixel. Everything that a
/// `PaneView` draws is over the terminal, its `.background` too: one opaque
/// fill hid every observed terminal for weeks (#1313). An overlay that is added
/// to `PaneView` gets a case here.
@MainActor
@Suite(.serialized)
struct TerminalCoverPictureTests {
    private static let red = TerminalPictureFixture.red
    private static let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    private static let yellow = NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)

    /// Shows `arrange`'s Panes, with red in the place of every terminal.
    private func show(
        _ look: TerminalPictureFixture.Look, animations: TerminalPictureFixture.Animations = .asInTheApp,
        arrange: (AppStateStore, SessionRuntime) throws -> Void = { _, _ in },
        _ read: (TerminalPictureFixture, [PaneRuntime]) async throws -> Void
    ) async throws {
        let fixture = try TerminalPictureFixture(look: look, animations: animations, arrange: arrange)
        defer { fixture.tearDown() }
        let panes = fixture.windowRuntime.sessions[0].tree.allPanes
        let active = panes.filter { $0.kind == .terminal }.compactMap(\.activeTab)
        await fixture.waitForTerminals(active)
        // The toolbar comes after the first layout, and moves the Panes a little.
        await fixture.probe.settleConverged()
        for tab in active { try fixture.fill(tab) }
        try await read(fixture, panes)
    }

    private func split(_ store: AppStateStore, _ session: SessionRuntime) throws {
        try #require(store.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal) != nil)
    }

    private func middle(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    /// Far enough inside for the focus border's rounded corner.
    private func corners(_ frame: CGRect) -> [CGPoint] {
        let inner = frame.insetBy(dx: 14, dy: 14)
        return [
            CGPoint(x: inner.minX, y: inner.minY), CGPoint(x: inner.maxX, y: inner.minY),
            CGPoint(x: inner.minX, y: inner.maxY), CGPoint(x: inner.maxX, y: inner.maxY),
        ]
    }

    private func expect(
        _ color: NSColor, at points: [CGPoint], in picture: ProbePicture, _ comment: String = "", sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        for point in points {
            let seen = try picture.color(at: point)
            #expect(seen.isLike(color), "\(comment) at \(point): \(seen)", sourceLocation: sourceLocation)
        }
    }

    /// Two terminals side by side, one of them with the focus.
    @Test(arguments: TerminalPictureFixture.Look.allCases)
    func nothingCoversATerminal(look: TerminalPictureFixture.Look) async throws {
        try await show(look, arrange: split) { fixture, panes in
            let picture = try fixture.picture()
            for pane in panes {
                let frame = try fixture.frame(of: try #require(pane.activeTab))
                let hasFocus = fixture.windowRuntime.sessions[0].tree.focusedPaneID == pane.id
                try expect(Self.red, at: [middle(frame)] + corners(frame), in: picture, hasFocus ? "the focused terminal" : "the other terminal")
            }
        }
    }

    @Test func theActiveTabsTerminalIsTheOneSeen() async throws {
        try await show(.theme, arrange: { _, session in session.tree.allPanes[0].addTab() }) { fixture, panes in
            let pane = panes[0], tabs = pane.tabs
            let colors = [Self.red, TerminalPictureFixture.magenta]
            for index in [0, 1, 0] {
                pane.activeTabID = tabs[index].id
                await fixture.waitForTerminals([tabs[index]])
                try fixture.fill(tabs[index], with: colors[index])
                await fixture.probe.settleConverged()
                let frame = try fixture.frame(of: tabs[index])
                try expect(colors[index], at: [middle(frame)] + corners(frame), in: try fixture.picture(), "Tab \(index + 1)")
            }
        }
    }

    /// Both Sessions stay laid out, one over the other.
    @Test func theSelectedSessionsTerminalIsTheOneSeen() async throws {
        var sessions: [SessionRuntime] = []
        try await show(.theme, arrange: { store, session in
            sessions = [session, try #require(store.addSession())]
            store.windows[0].selectedSessionID = session.id
        }) { fixture, _ in
            let colors = [Self.red, TerminalPictureFixture.magenta]
            for index in [1, 0, 1] {
                fixture.windowRuntime.selectedSessionID = sessions[index].id
                let tab = try #require(sessions[index].tree.allPanes[0].activeTab)
                await fixture.waitForTerminals([tab])
                try fixture.fill(tab, with: colors[index])
                await fixture.probe.settleConverged()
                let frame = try fixture.frame(of: tab)
                try expect(colors[index], at: [middle(frame)] + corners(frame), in: try fixture.picture(), "Session \(index + 1)")
            }
        }
    }

    /// The other Pane takes all of the room, and gives it back.
    @Test func aPaneIsSeenAgainAfterItWasHidden() async throws {
        try await show(.theme, animations: .none, arrange: split) { fixture, panes in
            let tabs = try panes.map { try #require($0.activeTab) }
            try fixture.fill(tabs[0], with: TerminalPictureFixture.magenta)
            let before = try tabs.map { try fixture.frame(of: $0) }
            fixture.windowRuntime.hidePane(id: panes[0].id)
            await fixture.probe.pump { ((try? fixture.frame(of: tabs[1]).minX) ?? .infinity) < before[0].midX }
            let alone = try fixture.frame(of: tabs[1])
            try expect(Self.red, at: [middle(alone)] + corners(alone), in: try fixture.picture(), "alone")
            fixture.windowRuntime.showPane(id: panes[0].id)
            await fixture.probe.pump { (try? tabs.map { try fixture.frame(of: $0) }) == before }
            let picture = try fixture.picture()
            try expect(TerminalPictureFixture.magenta, at: [middle(before[0])] + corners(before[0]), in: picture, "shown again")
            try expect(Self.red, at: [middle(before[1])] + corners(before[1]), in: picture, "beside it")
        }
    }

    /// The left Pane rings while the right one has the focus. The flash stands
    /// still at its start, so the picture can't come too late for it.
    @Test func theFocusBorderAndTheBellFlashAreOnlyLines() async throws {
        try await show(.theme, animations: .standStill, arrange: split) { fixture, panes in
            let (ringing, focused) = (panes[0], panes[1])
            fixture.windowRuntime.sessions[0].tree.focusedPaneID = focused.id
            let left = try fixture.frame(of: try #require(ringing.activeTab)), right = try fixture.frame(of: try #require(focused.activeTab))
            /// A line's green, which the terminal's red has none of.
            @MainActor func line(_ frame: CGRect) throws -> CGFloat {
                try fixture.picture().color(at: CGPoint(x: frame.minX + 1, y: frame.midY)).greenComponent
            }
            await fixture.probe.pump { ((try? line(right)) ?? 0) > 0.4 }
            #expect(try line(left) < 0.2, "the other Pane has a line without a bell")
            try #require(ringing.activeTab).bellCount += 1
            await fixture.probe.pump { ((try? line(left)) ?? 0) > 0.8 }
            let picture = try fixture.picture()
            for frame in [left, right] {
                let inside = [CGPoint(x: frame.minX + 5, y: frame.midY), CGPoint(x: frame.maxX - 5, y: frame.midY), CGPoint(x: frame.midX, y: frame.maxY - 5)]
                try expect(Self.red, at: [middle(frame)] + inside, in: picture, frame == left ? "in the flash" : "in the focus border")
            }
        }
    }

    /// While files are dragged over the terminal.
    @Test func theDropHighlightIsOnlyALine() async throws {
        try await show(.theme) { fixture, panes in
            let tab = try #require(panes[0].activeTab), frame = try fixture.frame(of: tab)
            let edge = CGPoint(x: frame.minX + 1, y: frame.midY)
            try expect(Self.red, at: [edge], in: try fixture.picture(), "before the drag")
            tab.isDragHovering = true
            await fixture.probe.pump { ((try? fixture.picture().color(at: edge).greenComponent) ?? 0) > 0.8 }
            try expect(Self.red, at: [middle(frame)] + corners(frame), in: try fixture.picture(), "under the drag")
        }
    }

    @Test func aNoticeCoversOnlyItsCorner() async throws {
        try await show(.theme) { fixture, panes in
            let tab = try #require(panes[0].activeTab)
            let frame = try fixture.frame(of: tab)
            // Between the notice's right edge, 10 pt from the Pane's, and its text.
            let notice = CGPoint(x: frame.maxX - 14, y: frame.maxY - 20)
            try expect(Self.red, at: [notice], in: try fixture.picture(), "before the notice")
            tab.clipboardNotice = PaneNotice(message: "Path on gordon copied")
            await fixture.probe.pump { (try? fixture.picture().color(at: notice).isLike(Self.yellow)) == true }
            let beside = CGPoint(x: frame.maxX - 300, y: notice.y), above = CGPoint(x: notice.x, y: frame.maxY - 60)
            try expect(Self.red, at: [middle(frame), beside, above] + corners(frame).dropLast(), in: try fixture.picture(), "beside the notice")
        }
    }

    /// Magenta lies behind the terminals and the view.
    @Test(arguments: [TerminalPictureFixture.Look.theme, .seeThrough])
    func aViewPaneHidesWhatIsBelowIt(look: TerminalPictureFixture.Look) async throws {
        try await show(look, arrange: { store, session in
            store.splitPane(id: session.tree.allPanes[0].id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil })
        }) { fixture, panes in
            try #require(panes.map(\.kind) == [.terminal, .systemMetrics])
            try fixture.fillBelow(with: TerminalPictureFixture.magenta)
            let terminal = try fixture.frame(of: try #require(panes[0].activeTab)), picture = try fixture.picture()
            let left = terminal.maxX + 20, right = fixture.probe.root.bounds.width - 20
            let view = [terminal.minY + 20, terminal.maxY - 20].flatMap { y in [left, right].map { CGPoint(x: $0, y: y) } }
            let header = CGPoint(x: (left + right) / 2, y: terminal.minY - 10)
            try expect(Self.yellow, at: view + [header], in: picture, "the view")
            try expect(Self.red, at: [middle(terminal)], in: picture, "the terminal beside it")
        }
    }

    /// The terminal itself is taken away, so the picture shows what is under it.
    @Test(arguments: [TerminalPictureFixture.Look.theme, .seeThrough])
    func theWindowBehindATerminalIsClearOnlyWhenSeeThrough(look: TerminalPictureFixture.Look) async throws {
        try await show(look) { fixture, panes in
            let tab = try #require(panes[0].activeTab), frame = try fixture.frame(of: tab)
            try fixture.takeAway(tab)
            let picture = try fixture.picture()
            for point in [middle(frame)] + corners(frame) {
                let color = try picture.color(at: point)
                #expect(look == .seeThrough ? color.isClear : color.isLike(Self.blue), "at \(point): \(color)")
            }
        }
    }
}
