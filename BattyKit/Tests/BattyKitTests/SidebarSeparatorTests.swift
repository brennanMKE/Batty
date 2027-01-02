// SidebarSeparatorTests.swift

import AppKit
import SwiftUI
import Testing
import BattyTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport

/// #0967: with "Move sessions you work in into the top 5" on and more than 5
/// Sessions, a line is under the 5th Session and its Pane rows.
@MainActor
struct SidebarSeparatorTests {

    /// The production Sidebar in a window, every Session collapsed.
    @MainActor
    private struct Sidebar {
        let testDefaults: TestDefaults
        let fixture: SessionDetailFixture
        let outline: SessionSidebarOutlineView
        let coordinator: SessionSidebarCoordinator

        var windowRuntime: WindowRuntime { fixture.windowRuntime }
        var sessions: [SessionRuntime] { fixture.windowRuntime.sessions }
        var line: SidebarSeparatorLine { outline.separatorLine }

        /// At least four Sessions. The fifth and later ones have two Panes.
        init(sessionCount: Int = 8, isOn: Bool = true) async throws {
            testDefaults = TestDefaults()
            testDefaults.defaults.set(isOn, forKey: SettingsPreference.autoPromoteSessionsKey)
            fixture = SessionDetailFixture.standard(
                extraSessions: sessionCount - 4,
                size: CGSize(width: 900, height: 700),
                store: AppStateStore(preferences: testDefaults.defaults)
            ) { _, windowRuntime in
                for session in windowRuntime.sessions { session.isPaneListExpanded = false }
            }
            await fixture.probe.settleConverged()
            await fixture.probe.settleConverged()
            outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
            coordinator = try #require(outline.delegate as? SessionSidebarCoordinator)
            coordinator.reducesMotion = { false }
        }

        func settle() async { await fixture.probe.settleConverged() }

        func tearDown() {
            fixture.tearDown()
            testDefaults.tearDown()
        }

        func setSetting(_ isOn: Bool) {
            fixture.store.preferences.set(isOn, forKey: SettingsPreference.autoPromoteSessionsKey)
        }

        /// The top edge of the 6th Session's row, less the line's height.
        func expectedY() throws -> CGFloat {
            try #require(sessions.count > 5)
            let row = outline.row(forItem: sessions[5])
            try #require(row >= 0)
            return outline.rect(ofRow: row).minY - 1
        }

        func expectLineUnderTheFifth(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(!line.isHidden, "\(label): hidden", sourceLocation: sourceLocation)
            let expected = NSRect(x: 0, y: try expectedY(), width: outline.bounds.width, height: 1)
            #expect(line.frame == expected, "\(label)", sourceLocation: sourceLocation)
        }
    }

    @Test func theLineIsHiddenWithTheSettingOff() async throws {
        let sidebar = try await Sidebar(isOn: false)
        defer { sidebar.tearDown() }
        #expect(sidebar.sessions.count == 8)
        #expect(sidebar.line.superview === sidebar.outline)
        #expect(sidebar.line.isHidden)
    }

    @Test func switchingTheSettingShowsAndHidesTheLineWithoutTouchingRows() async throws {
        let sidebar = try await Sidebar(isOn: false)
        defer { sidebar.tearDown() }
        let outline = sidebar.outline

        func rowViews() -> [ObjectIdentifier?] {
            (0..<outline.numberOfRows).map { outline.rowView(atRow: $0, makeIfNecessary: false).map { ObjectIdentifier($0) } }
        }
        func rowRects() -> [NSRect] { (0..<outline.numberOfRows).map { outline.rect(ofRow: $0) } }
        let views = rowViews()
        let rects = rowRects()
        #expect(views.count == 8 && !views.contains(nil))

        sidebar.setSetting(true)
        await sidebar.fixture.probe.pump(until: { !sidebar.line.isHidden })
        try sidebar.expectLineUnderTheFifth("on")
        #expect(rowViews() == views)
        #expect(rowRects() == rects)

        sidebar.setSetting(false)
        await sidebar.fixture.probe.pump(until: { sidebar.line.isHidden })
        #expect(rowViews() == views)
        #expect(rowRects() == rects)
    }

    @Test func theLineFollowsAddedAndClosedSessions() async throws {
        let sidebar = try await Sidebar(sessionCount: 5)
        defer { sidebar.tearDown() }
        let windowRuntime = sidebar.windowRuntime
        #expect(sidebar.line.isHidden)

        _ = windowRuntime.addSession()
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("6 Sessions")

        _ = windowRuntime.addSession()
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("7 Sessions")

        sidebar.sessions[1].isPaneListExpanded = true
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("the 2nd expanded")
        let before = sidebar.line.frame.minY

        windowRuntime.removeSession(id: sidebar.sessions[1].id)
        await sidebar.settle()
        #expect(sidebar.sessions.count == 6)
        try sidebar.expectLineUnderTheFifth("one of the top 5 closed")
        #expect(sidebar.line.frame.minY < before)

        windowRuntime.removeSession(id: sidebar.sessions[0].id)
        await sidebar.settle()
        #expect(sidebar.sessions.count == 5)
        #expect(sidebar.line.isHidden)
    }

    @Test func theLineGoesBelowTheFifthSessionsPaneRows() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let sessions = sidebar.sessions
        let start = sidebar.line.frame.minY

        sessions[4].isPaneListExpanded = true
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("the 5th expanded")
        let belowPanes = sidebar.line.frame.minY
        #expect(belowPanes == start + 64)

        sessions[5].isPaneListExpanded = true
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("the 6th expanded")
        #expect(sidebar.line.frame.minY == belowPanes)

        sessions[0].isPaneListExpanded = true
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("the 1st expanded")
        #expect(sidebar.line.frame.minY == belowPanes + 32)

        sessions[4].isPaneListExpanded = false
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("the 5th collapsed")
        #expect(sidebar.line.frame.minY == start + 32)
    }

    @Test func theLineStaysWhileAPromotionSlides() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let before = sidebar.line.frame
        let promoted = sidebar.sessions[7]
        sidebar.windowRuntime.noteSessionWorked(id: promoted.id)
        sidebar.fixture.probe.window.layoutIfNeeded()
        #expect(sidebar.outline.row(forItem: promoted) == 4)
        try sidebar.expectLineUnderTheFifth("promoted")
        #expect(sidebar.line.frame == before)
        #expect(try #require(sidebar.line.layer).animationKeys() ?? [] == [])
    }

    @Test func aPromotionThatChangesTheTopGroupsHeightMovesTheLine() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let promoted = sidebar.sessions[7]
        promoted.isPaneListExpanded = true
        await sidebar.settle()
        let before = sidebar.line.frame.minY

        sidebar.windowRuntime.noteSessionWorked(id: promoted.id)
        sidebar.fixture.probe.window.layoutIfNeeded()
        #expect(sidebar.sessions[4] === promoted)
        try sidebar.expectLineUnderTheFifth("promoted")
        #expect(sidebar.line.frame.minY == before + 64)
        #expect(try #require(sidebar.line.layer).animationKeys() ?? [] == [])
    }

    @Test func aDropLeavesTheLineUnderTheFifthSession() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let dragged = sidebar.sessions[7]
        let crossing = sidebar.sessions[4]
        crossing.isPaneListExpanded = true
        await sidebar.settle()
        let before = sidebar.line.frame.minY

        sidebar.coordinator.moveSession(from: 7, toRootIndex: 1)
        await sidebar.settle()
        #expect(sidebar.sessions[1] === dragged)
        #expect(sidebar.sessions[5] === crossing)
        try sidebar.expectLineUnderTheFifth("dropped")
        #expect(sidebar.line.frame.minY == before - 64)
    }

    @Test func theRailHasTheLineAndNamesGetItBack() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        sidebar.sessions[1].isPaneListExpanded = true
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("names")
        let names = sidebar.line.frame.minY

        sidebar.windowRuntime.sidebarStyle = .symbols
        await sidebar.settle()
        #expect(sidebar.outline.numberOfRows == 8)
        try sidebar.expectLineUnderTheFifth("rail")
        #expect(sidebar.line.frame.minY != names)
        #expect(sidebar.line.inset == 8)

        sidebar.windowRuntime.sidebarStyle = .names
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("names again")
        #expect(sidebar.line.frame.minY == names)
        #expect(sidebar.line.inset == 12)
    }

    @Test func theLineIsDecorative() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let line = sidebar.line
        try sidebar.expectLineUnderTheFifth("start")
        #expect(!line.isAccessibilityElement())
        let children = sidebar.outline.accessibilityChildren() ?? []
        #expect(!children.isEmpty)
        #expect(!children.contains { ($0 as AnyObject) === line })
        #expect(line.hitTest(NSPoint(x: line.frame.midX, y: line.frame.midY)) == nil)
        #expect(try #require(line.layer).zPosition > 0)
        #expect(sidebar.outline.numberOfRows == 8)
    }

    @Test func theLineKeepsTheSidebarsWidth() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let before = sidebar.outline.bounds.width
        #expect(sidebar.line.frame.width == before)

        sidebar.fixture.probe.resize(to: CGSize(width: 1300, height: 600))
        await sidebar.settle()
        try sidebar.expectLineUnderTheFifth("window resized")

        let split = try #require(sidebar.fixture.probe.allViews().compactMap { $0 as? NSSplitView }
            .first { sidebar.outline.isDescendant(of: $0) })
        split.setPosition(before + 60, ofDividerAt: 0)
        await sidebar.settle()
        #expect(sidebar.outline.bounds.width != before, "the Sidebar kept its width")
        try sidebar.expectLineUnderTheFifth("Sidebar resized")
    }

    /// A themed row fills its whole background, and the outline adds its row
    /// views above the line, so only the layer order keeps the line in sight.
    /// `CALayer.render(in:)` ignores `zPosition`, so a picture of the outline
    /// can't show this; the order and the line's own picture can.
    @Test func theLineIsDrawnAboveThemedRows() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let outline = sidebar.outline
        let line = sidebar.line
        sidebar.coordinator.apply(outline: outline, style: SidebarRowStyle(sidebarFill: .blue, divider: Color(.sRGB, red: 1, green: 0, blue: 0)))
        sidebar.fixture.probe.window.displayIfNeeded()

        let lineLayer = try #require(line.layer)
        #expect(lineLayer.superlayer === outline.layer)
        for row in 0..<outline.numberOfRows {
            let rowLayer = try #require(outline.rowView(atRow: row, makeIfNecessary: false)?.layer)
            #expect(rowLayer.superlayer === outline.layer, "row \(row)")
            #expect(rowLayer.zPosition < lineLayer.zPosition, "row \(row)")
        }

        let picture = try ProbePicture(line)
        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        #expect(try picture.color(at: CGPoint(x: line.bounds.midX, y: 0.5)).distance(to: red) < 0.1)
        #expect(try picture.color(at: CGPoint(x: 11, y: 0.5)).alphaComponent == 0)
        #expect(try picture.color(at: CGPoint(x: line.bounds.maxX - 11, y: 0.5)).alphaComponent == 0)
    }

    /// The outline places the line in its own `layout()`, which must not lead
    /// to another pass.
    @Test func placingTheLineInLayoutAsksForNoOtherPass() async throws {
        let sidebar = try await Sidebar()
        defer { sidebar.tearDown() }
        let probe = sidebar.fixture.probe
        let placed = sidebar.line.frame

        sidebar.line.frame = NSRect(x: 0, y: 3, width: 40, height: 1)
        #expect(sidebar.outline.needsLayout)
        probe.window.resetCounts()
        probe.window.layoutIfNeeded()
        #expect(sidebar.line.frame == placed)
        #expect(probe.dirtyViews().isEmpty)
        #expect(probe.window.postNeedsLayoutCalls == 0)
        #expect(probe.window.postNeedsUpdateConstraintsCalls == 0)
    }

    @Test func theLineUsesTheThemesDividerOrTheSystemSeparator() {
        let store = AppStateStore()
        let coordinator = SessionSidebarCoordinator(
            windowRuntime: store.windows[0], store: store, style: SidebarRowStyle(), actions: SidebarRowActions())
        let outline = SessionSidebarOutlineView()
        outline.dataSource = coordinator
        outline.delegate = coordinator

        coordinator.apply(outline: outline, style: SidebarRowStyle(divider: .red))
        #expect(outline.separatorLine.color == NSColor(Color.red))
        coordinator.apply(outline: outline, style: SidebarRowStyle())
        #expect(outline.separatorLine.color == .separatorColor)
    }
}
