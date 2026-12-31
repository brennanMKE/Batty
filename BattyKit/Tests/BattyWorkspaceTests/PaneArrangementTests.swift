// PaneArrangementTests.swift

import AppKit
import GhosttyTerminal
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// #1319: two changes of a Session's Panes in quick succession. SwiftUI keeps
/// the views of the first arrangement while the change is animated and takes
/// them back for the next; their frames are then old news to them. The change
/// that comes in the same main-queue turn needs no animation for that.
@MainActor
@Suite(.serialized)
struct PaneArrangementTests {
    /// Every size a terminal's view gets, which is what its shell is told.
    private final class SizeLog: NSObject {
        private(set) var changes: [ObjectIdentifier: [CGSize]] = [:]
        private var last: [ObjectIdentifier: CGSize] = [:]

        func watch(_ view: NSView) {
            last[ObjectIdentifier(view)] = view.frame.size
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(frameChanged), name: NSView.frameDidChangeNotification, object: view)
        }

        @objc private func frameChanged(_ note: Notification) {
            guard let view = note.object as? NSView, view.frame.size != last[ObjectIdentifier(view)] else { return }
            last[ObjectIdentifier(view)] = view.frame.size
            changes[ObjectIdentifier(view), default: []].append(view.frame.size)
        }
    }

    /// A Session with two terminals side by side, on screen for AppKit but left of every display.
    @MainActor
    private final class World {
        let fixture: SessionDetailFixture
        let sizes = SizeLog()
        let left: PaneRuntime
        let right: PaneRuntime
        private let testDefaults: TestDefaults

        var window: WindowRuntime { fixture.windowRuntime }
        var session: SessionRuntime { window.sessions[0] }
        var tree: SplitTree { session.tree }

        /// `isLeftHidden`: from the start, so that no animation runs.
        init(isLeftHidden: Bool) async throws {
            let testDefaults = TestDefaults()
            self.testDefaults = testDefaults
            fixture = SessionDetailFixture(store: AppStateStore(preferences: testDefaults.defaults), size: CGSize(width: 1100, height: 600)) { store, window in
                let first = window.sessions[0].tree.allPanes[0]
                store.splitPane(id: first.id, direction: .horizontal)
                if isLeftHidden { window.hidePane(id: first.id) }
            }
            let panes = fixture.windowRuntime.sessions[0].tree.allPanes
            (left, right) = (panes[0], try #require(panes.last))
            try #require(left !== right)
            fixture.probe.window.orderInOffscreen()
            await fixture.probe.pump { [self] in areBesideEachOther(tree.visiblePanes) }
            await fixture.probe.settleConverged()
            for pane in tree.visiblePanes { sizes.watch(try view(of: pane)) }
        }

        func tearDown() {
            fixture.tearDown()
            testDefaults.tearDown()
        }

        func view(of pane: PaneRuntime) throws -> AppTerminalView { try #require(pane.activeTab?.terminalNSView) }

        /// The terminals of `panes` are seen, from left to right, with nothing
        /// but a divider between them, over the whole width of their Panes, and
        /// `PaneFrameTracker` knows these Panes in the same places.
        func areBesideEachOther(_ panes: [PaneRuntime]) -> Bool {
            let views = panes.compactMap { $0.activeTab?.terminalNSView }
            guard views.count == panes.count, let host = views.first?.superview, views.allSatisfy({ !$0.isHidden && $0.frame.width > 50 }) else { return false }
            var edge: CGFloat = 0
            for (index, pane) in panes.enumerated() {
                let frame = views[index].frame
                guard abs(frame.minX - edge) < 1, let tracked = session.paneFrames.frames[pane.id],
                      abs(tracked.minX - frame.minX) < 1, abs(tracked.width - frame.width) < 1 else { return false }
                edge = frame.maxX + 4
            }
            return abs(edge - 4 - host.bounds.width) < 1
        }

        /// Waits until `panes` fill the window, and checks that it stays so.
        func expectOnly(_ panes: PaneRuntime..., sourceLocation: SourceLocation = #_sourceLocation) async {
            await fixture.probe.pump(until: { areBesideEachOther(panes) }, sourceLocation: sourceLocation)
            // Some more turns; an animation can still run, so this may end without having settled.
            _ = await fixture.probe.settle(sourceLocation: sourceLocation)
            #expect(areBesideEachOther(panes), "\(panes.map { $0.activeTab?.terminalNSView?.frame ?? .null }), \(session.paneFrames.frames)", sourceLocation: sourceLocation)
        }

        /// Nil without a terminal.
        func widths(of pane: PaneRuntime) -> [CGFloat]? {
            guard let view = pane.activeTab?.terminalNSView else { return nil }
            return (sizes.changes[ObjectIdentifier(view)] ?? []).map(\.width)
        }

        func oneTurn() async {
            fixture.probe.window.layoutIfNeeded()
            await fixture.probe.mainTurn()
        }

        func split(_ pane: PaneRuntime) throws -> PaneRuntime {
            let id = try #require(fixture.store.splitPane(id: pane.id, direction: .horizontal))
            return try #require(tree.allPanes.first { $0.id == id })
        }
    }

    private func withWorld(isLeftHidden: Bool = false, _ body: (World) async throws -> Void) async throws {
        let world = try await World(isLeftHidden: isLeftHidden)
        defer { world.tearDown() }
        try await body(world)
    }

    // MARK: - In one turn

    @Test(arguments: [true, false])
    func aPaneHiddenAndShownInOneTurnIsSeen(isLeft: Bool) async throws {
        try await withWorld { w in
            let pane = isLeft ? w.left : w.right
            w.window.hidePane(id: pane.id)
            w.window.showPane(id: pane.id)
            await w.expectOnly(w.left, w.right)
            for pane in [w.left, w.right] { #expect(w.widths(of: pane) == [], "a shell got another size for nothing") }
        }
    }

    @Test func closingAPaneRightAfterASplitKeepsTheFramesForTheArrows() async throws {
        try await withWorld { w in
            let new = try w.split(w.right)
            w.window.closePane(id: w.left.id, refuseIfAppsLastPane: false, force: true)
            await w.expectOnly(w.right, new)
            w.tree.focusedPaneID = new.id
            w.window.focusPane(adjacent: .left)
            #expect(w.tree.focusedPaneID == w.right.id)
            w.window.focusPane(adjacent: .right)
            #expect(w.tree.focusedPaneID == new.id)
        }
    }

    /// A swap leaves each view where it is and gives it the other Pane.
    @Test func theArrowsFollowASwap() async throws {
        try await withWorld { w in
            w.tree.swapPanes(id: w.left.id, with: w.right.id)
            await w.expectOnly(w.right, w.left)
            w.tree.focusedPaneID = w.left.id
            w.window.focusPane(adjacent: .left)
            #expect(w.tree.focusedPaneID == w.right.id)
        }
    }

    /// Its frame stays with the tracker until its view is gone.
    @Test func theArrowsDontReachAPaneThatWasJustHidden() async throws {
        try await withWorld { w in
            w.tree.focusedPaneID = w.right.id
            w.window.hidePane(id: w.left.id)
            #expect(w.session.paneFrames.frames[w.left.id] != nil, "fixture: the frame went at once")
            w.window.focusPane(adjacent: .left)
            #expect(w.tree.focusedPaneID == w.right.id)
        }
    }

    // MARK: - One change

    /// The view that the split replaces stays for a moment in the place that
    /// both Panes now share, and reports that.
    @Test func aPaneThatIsSplitGetsItsOwnHalfOnly() async throws {
        try await withWorld { w in
            w.tree.focusedPaneID = w.left.id
            _ = await w.fixture.probe.settle()
            let new = try w.split(w.right)
            await w.expectOnly(w.left, w.right, new)
            for pane in [w.left, w.right] { #expect(w.widths(of: pane)?.count == 1) }
        }
    }

    @Test func aPaneBelowBothMakesThemLowerOnly() async throws {
        try await withWorld { w in
            let widths = try [w.left, w.right].map { try w.view(of: $0).frame.width }
            let below = w.tree.splitFullDimension(direction: .vertical)
            await w.fixture.probe.pump { (below.activeTab?.terminalNSView?.frame.width ?? 0) > widths[0] * 1.5 }
            await w.expectOnly(w.left, w.right)
            for (pane, width) in zip([w.left, w.right], widths) { #expect(w.widths(of: pane) == [width]) }
        }
    }

    // MARK: - While the first change is animated

    /// Makes `change` with an animation that outlasts the test, so the views
    /// of the arrangement before it are certainly there for the next one,
    /// however busy the Mac is.
    private func whileAnimated(_ w: World, _ change: () -> Void) async {
        withAnimation(.linear(duration: 3600), change)
        await w.oneTurn()
    }

    @Test(arguments: [true, false])
    func aPaneShownAgainAfterOneTurnHasItsNeighborBesideIt(isLeft: Bool) async throws {
        try await withWorld { w in
            let (pane, neighbor) = isLeft ? (w.left, w.right) : (w.right, w.left)
            let width = try w.view(of: neighbor).frame.width
            await whileAnimated(w) { w.window.hidePane(id: pane.id) }
            #expect(w.widths(of: neighbor)?.count == 1)
            #expect(w.session.paneFrames.frames[pane.id] != nil, "fixture: the hidden Pane's view has gone")
            w.window.showPane(id: pane.id)
            await w.expectOnly(w.left, w.right)
            #expect(w.widths(of: pane) == [])
            // Alone, then beside it again, and nothing between.
            let widths = try #require(w.widths(of: neighbor))
            #expect(widths.count == 2 && widths[0] > width && widths[1] == width, "\(widths)")
        }
    }

    @Test func hidingRightAfterShowingFillsTheWindow() async throws {
        try await withWorld(isLeftHidden: true) { w in
            await whileAnimated(w) { w.window.showPane(id: w.left.id) }
            #expect(w.widths(of: w.right)?.count == 1)
            w.window.hidePane(id: w.left.id)
            await w.expectOnly(w.right)
        }
    }

    /// The leaving views report the window's new size too, for the places they had.
    @Test func aWindowResizedBetweenHidingAndShowing() async throws {
        try await withWorld { w in
            let width = try w.view(of: w.right).frame.width
            await whileAnimated(w) { w.window.hidePane(id: w.left.id) }
            w.fixture.probe.resize(to: CGSize(width: 1000, height: 500))
            await w.oneTurn()
            let widths = try #require(w.widths(of: w.right))
            #expect(!widths.isEmpty && widths.allSatisfy { $0 > width * 1.5 }, "\(widths) while it was alone")
            w.window.showPane(id: w.left.id)
            await w.expectOnly(w.left, w.right)
        }
    }

    // MARK: - Out of sight

    /// Its placeholders are mounted too, and nothing shows them until the
    /// Session is selected.
    @Test(arguments: [true, false])
    func aSessionInTheBackgroundIsInPlaceWhenItIsSelected(changesWhileSelected: Bool) async throws {
        try await withWorld { w in
            let first = w.session.id
            if !changesWhileSelected {
                w.window.addSession()
                #expect(w.window.selectedSessionID != first)
                _ = await w.fixture.probe.settle()
            }
            w.window.hidePane(id: w.left.id)
            await w.oneTurn()
            w.window.showPane(id: w.left.id)
            let new = try w.split(w.right)
            if changesWhileSelected { w.window.addSession() }
            await w.oneTurn()
            #expect(try w.view(of: w.left).isHidden)
            w.fixture.probe.resize(to: CGSize(width: 1000, height: 500))
            _ = await w.fixture.probe.settle()
            w.window.selectedSessionID = first
            await w.expectOnly(w.left, w.right, new)
        }
    }

    /// A Tab behind another one keeps its placeholder, and a Pane's number
    /// goes up without its Tab being shown.
    @Test func aTabInTheBackgroundIsInPlaceWhenItIsChosen() async throws {
        try await withWorld { w in
            let back = try #require(w.right.activeTab)
            w.right.addTab()
            let front = try #require(w.right.activeTab)
            #expect(front !== back)
            _ = await w.fixture.probe.settle()
            w.window.hidePane(id: w.right.id)
            w.window.showPane(id: w.right.id)
            w.tree.swapPanes(id: w.left.id, with: w.right.id)
            await w.expectOnly(w.right, w.left)
            #expect(back.terminalNSView?.isHidden == true)
            w.right.activeTabID = back.id
            await w.expectOnly(w.right, w.left)
            #expect(front.terminalNSView?.isHidden == true)
        }
    }

    /// The view Pane has no placeholder to report. A guard: right without the number too.
    @Test func aViewPaneHiddenAndShownLeavesTheTerminalsInPlace() async throws {
        try await withWorld { w in
            let id = try #require(w.fixture.store.splitPane(id: w.left.id, direction: .vertical, kind: .processStatus, keepsFocus: true))
            _ = await w.fixture.probe.settle()
            let height = try w.view(of: w.left).frame.height
            #expect(height < (try w.view(of: w.right).frame.height) * 0.6)
            await whileAnimated(w) { w.window.hidePane(id: id) }
            #expect(try w.view(of: w.left).frame.height == w.view(of: w.right).frame.height)
            w.window.showPane(id: id)
            await w.expectOnly(w.left, w.right)
            #expect(try w.view(of: w.left).frame.height == height)
        }
    }

    // MARK: - Nothing to do

    /// A divider and a window move often; neither is another arrangement.
    @Test func aMovedDividerAndAResizedWindowKeepTheArrangement() async throws {
        try await withWorld { w in
            let arrangement = w.tree.arrangement
            guard case .split(let id, _, _, _, _) = w.tree.root else { throw CancellationError() }
            w.tree.updateRatio(forSplitID: id, to: 0.3)
            await w.expectOnly(w.left, w.right)
            for pane in [w.left, w.right] { #expect(w.widths(of: pane)?.count == 1) }
            w.fixture.probe.resize(to: CGSize(width: 900, height: 500))
            await w.expectOnly(w.left, w.right)
            #expect(w.tree.arrangement == arrangement)
        }
    }
}
