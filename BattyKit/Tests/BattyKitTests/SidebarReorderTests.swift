// SidebarReorderTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// #0966: a Session promoted into the top 5 slides to its slot, while a drop,
/// Reduce Motion and any change of the rows themselves reload as before.
@MainActor
struct SidebarReorderTests {

    private typealias Move = SidebarReorder.Move

    // MARK: - Moves

    private func applying(_ moves: [Move], to order: [Int]) -> [Int] {
        var order = order
        for move in moves { order.insert(order.remove(at: move.from), at: move.to) }
        return order
    }

    private func permutations(_ items: [Int]) -> [[Int]] {
        guard !items.isEmpty else { return [[]] }
        return items.indices.flatMap { index -> [[Int]] in
            var rest = items
            let item = rest.remove(at: index)
            return permutations(rest).map { [item] + $0 }
        }
    }

    /// The order after promoting `source` while `victim` is the least
    /// recently worked top Session.
    private func promotion(of source: Int, into victim: Int, in ids: [UUID]) throws -> [UUID] {
        var lastWorked: [UUID: Date] = [:]
        for index in 0..<SessionPromotion.topCount where index != victim {
            lastWorked[ids[index]] = Date(timeIntervalSinceReferenceDate: 1)
        }
        return try #require(SessionPromotion.reorder(ids, promoting: ids[source], lastWorked: lastWorked))
    }

    @Test func promotionMovesThePromotedRowUpThenTheDisplacedRowToSixth() throws {
        let ids = (0..<9).map { _ in UUID() }
        for source in 5...8 {
            for victim in 0...3 {
                let order = try promotion(of: source, into: victim, in: ids)
                #expect(
                    SidebarReorder.moves(from: ids, to: order) == [Move(from: source, to: victim), Move(from: victim + 1, to: 5)],
                    "from \(source) into \(victim)"
                )
            }
        }
    }

    @Test func promotionIntoTheFifthSlotIsOneMove() throws {
        let ids = (0..<9).map { _ in UUID() }
        for source in 5...8 {
            let order = try promotion(of: source, into: 4, in: ids)
            let expected = source == 5 ? Move(from: 4, to: 5) : Move(from: source, to: 4)
            #expect(SidebarReorder.moves(from: ids, to: order) == [expected], "from \(source)")
        }
    }

    @Test func applyingTheMovesGivesTheNewOrder() throws {
        let start = Array(0..<5)
        let orders = permutations(start).filter { $0 != start }
        #expect(orders.count == 119)
        for order in orders {
            let moves = try #require(SidebarReorder.moves(from: start, to: order))
            #expect(applying(moves, to: start) == order)
            #expect(moves.count < start.count, "\(order): \(moves)")
        }
    }

    @Test func noMovesForAnEqualOrderOrAnotherSetOfSessions() {
        #expect(SidebarReorder.moves(from: [1, 2, 3], to: [1, 2, 3]) == nil)
        #expect(SidebarReorder.moves(from: [1, 2, 3], to: [1, 2, 3, 4]) == nil)
        #expect(SidebarReorder.moves(from: [1, 2, 3], to: [3, 1]) == nil)
        #expect(SidebarReorder.moves(from: [1, 2, 3], to: [4, 2, 1]) == nil)
        #expect(SidebarReorder.moves(from: [Int](), to: []) == nil)
    }

    // MARK: - The outline

    private final class RecordingOutlineView: NSOutlineView {
        var reloads = 0
        var moves: [Move] = []
        var durations: [TimeInterval] = []

        override func reloadData() {
            reloads += 1
            super.reloadData()
        }

        override func moveItem(at fromIndex: Int, inParent oldParent: Any?, to toIndex: Int, inParent newParent: Any?) {
            moves.append(Move(from: fromIndex, to: toIndex))
            durations.append(NSAnimationContext.current.duration)
            super.moveItem(at: fromIndex, inParent: oldParent, to: toIndex, inParent: newParent)
        }

        func resetRecord() {
            reloads = 0
            moves = []
            durations = []
        }
    }

    /// A coordinator and a recording outline without a window, already
    /// showing `store`'s Sessions.
    @MainActor
    private struct Sidebar {
        let store = AppStateStore()
        let windowRuntime: WindowRuntime
        let coordinator: SessionSidebarCoordinator
        let outline = RecordingOutlineView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))

        init(sessionCount: Int = 9, reducesMotion: Bool = false) {
            windowRuntime = store.windows[0]
            while windowRuntime.sessions.count < sessionCount { _ = windowRuntime.addSession() }
            windowRuntime.selectSession(at: 0)
            windowRuntime.sessionPromotionEnabled = { true }
            coordinator = SessionSidebarCoordinator(
                windowRuntime: windowRuntime, store: store, style: SidebarRowStyle(), actions: SidebarRowActions())
            coordinator.reducesMotion = { reducesMotion }
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("session"))
            outline.addTableColumn(column)
            outline.outlineTableColumn = column
            outline.dataSource = coordinator
            outline.delegate = coordinator
            coordinator.apply(outline: outline)
            outline.resetRecord()
        }

        /// Promotes the Session at `source`, with `victim` as the least
        /// recently worked of the top Sessions.
        func promote(_ source: Int, into victim: Int) {
            let sessions = windowRuntime.sessions
            for index in 0..<SessionPromotion.topCount where index != victim {
                windowRuntime.noteSessionWorked(id: sessions[index].id)
            }
            windowRuntime.noteSessionWorked(id: sessions[source].id)
        }

        /// Every row in order, by identity.
        var rows: [ObjectIdentifier?] {
            (0..<outline.numberOfRows).map { outline.item(atRow: $0).map { ObjectIdentifier($0 as AnyObject) } }
        }

        var modelRows: [ObjectIdentifier?] {
            windowRuntime.sessions.flatMap { session -> [ObjectIdentifier?] in
                let panes = session.isPaneListExpanded ? session.tree.panesSortedByColumnThenRow : []
                return [ObjectIdentifier(session)] + panes.map { ObjectIdentifier($0) }
            }
        }
    }

    @Test func aPromotionMovesRowsWithoutAReload() {
        let sidebar = Sidebar()
        let before = sidebar.windowRuntime.sessions.map(\.id)
        sidebar.promote(7, into: 2)
        #expect(sidebar.windowRuntime.sessions[2].id == before[7])
        #expect(sidebar.windowRuntime.sessions[5].id == before[2])

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            sidebar.coordinator.apply(outline: sidebar.outline)
        }
        #expect(sidebar.outline.moves == [Move(from: 7, to: 2), Move(from: 3, to: 5)])
        #expect(sidebar.outline.reloads == 0)
        #expect(sidebar.outline.durations == [SessionSidebarCoordinator.slideDuration, SessionSidebarCoordinator.slideDuration])
        #expect(SessionSidebarCoordinator.slideDuration > 0)
        #expect(sidebar.rows == sidebar.modelRows)
    }

    @Test func reduceMotionReordersWithAReload() {
        let sidebar = Sidebar(reducesMotion: true)
        let before = sidebar.windowRuntime.sessions.map(\.id)
        sidebar.promote(7, into: 2)
        #expect(sidebar.windowRuntime.sessions[2].id == before[7])

        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.isEmpty)
        #expect(sidebar.outline.reloads == 1)
        #expect(sidebar.rows == sidebar.modelRows)
    }

    @Test func aDropReordersWithAReload() {
        let sidebar = Sidebar()
        let before = sidebar.windowRuntime.sessions.map(\.id)
        sidebar.coordinator.moveSession(from: 7, toRootIndex: 4)
        #expect(sidebar.windowRuntime.sessions[4].id == before[7])
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.isEmpty)
        #expect(sidebar.outline.reloads == 1)
        #expect(sidebar.rows == sidebar.modelRows)

        sidebar.outline.resetRecord()
        sidebar.promote(8, into: 1)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves == [Move(from: 8, to: 1), Move(from: 2, to: 5)])
        #expect(sidebar.outline.reloads == 0)
        #expect(sidebar.rows == sidebar.modelRows)
    }

    @Test func aPromotionKeepsExpandedPaneRowsAndSelection() throws {
        let sidebar = Sidebar()
        let windowRuntime = sidebar.windowRuntime
        let promoted = windowRuntime.sessions[7]
        let displaced = windowRuntime.sessions[2]
        for session in [promoted, displaced] {
            let paneID = try #require(session.tree.allPanes.first?.id)
            #expect(sidebar.store.splitPane(id: paneID, direction: .horizontal) != nil)
            session.isPaneListExpanded = true
        }
        windowRuntime.selectSession(at: 7)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.numberOfRows == windowRuntime.sessions.count + 4)
        #expect(sidebar.outline.selectedRow == sidebar.outline.row(forItem: promoted))
        sidebar.outline.resetRecord()

        sidebar.promote(7, into: 2)
        #expect(windowRuntime.sessions[2] === promoted)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.count == 2)
        #expect(sidebar.outline.reloads == 0)
        #expect(sidebar.rows == sidebar.modelRows)
        for session in [promoted, displaced] {
            #expect(session.isPaneListExpanded)
            #expect(sidebar.outline.isItemExpanded(session))
        }
        #expect(sidebar.outline.selectedRow == 2)
        #expect(windowRuntime.selectedSessionID == promoted.id)
    }

    @Test func aPromotionWithAPaneChangeOrANewSessionReloads() throws {
        let sidebar = Sidebar()
        let windowRuntime = sidebar.windowRuntime
        let changed = windowRuntime.sessions[1]
        changed.isPaneListExpanded = true
        sidebar.coordinator.apply(outline: sidebar.outline)
        sidebar.outline.resetRecord()

        sidebar.promote(7, into: 2)
        let paneID = try #require(changed.tree.allPanes.first?.id)
        #expect(sidebar.store.splitPane(id: paneID, direction: .horizontal) != nil)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.isEmpty)
        #expect(sidebar.outline.reloads == 1)
        #expect(sidebar.rows == sidebar.modelRows)

        sidebar.outline.resetRecord()
        sidebar.promote(7, into: 3)
        _ = windowRuntime.addSession()
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.isEmpty)
        #expect(sidebar.outline.reloads == 1)
        #expect(sidebar.rows == sidebar.modelRows)
    }

    @Test func twoPromotionsInARowEndInTheModelsOrder() {
        let sidebar = Sidebar()
        sidebar.promote(7, into: 2)
        sidebar.coordinator.apply(outline: sidebar.outline)
        sidebar.promote(8, into: 0)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.count == 4)
        #expect(sidebar.rows == sidebar.modelRows)

        sidebar.promote(6, into: 1)
        sidebar.promote(8, into: 3)
        sidebar.coordinator.apply(outline: sidebar.outline)
        #expect(sidebar.outline.moves.count > 4)
        #expect(sidebar.outline.reloads == 0)
        #expect(sidebar.rows == sidebar.modelRows)
    }

    /// SwiftUI runs `updateNSView` inside its hosting view's layout. The rows
    /// must still get their position animation there, and keep it when the
    /// window lays out again. AppKit's own Reduce Motion handling is the
    /// Mac's, so the test needs it off.
    @Test(.enabled(if: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion is on"))
    func theRowsAnimateInsideSwiftUIsUpdate() async throws {
        let fixture = SessionDetailFixture.standard(extraSessions: 6, size: CGSize(width: 900, height: 700))
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        windowRuntime.sessionPromotionEnabled = { true }
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        let coordinator = try #require(outline.delegate as? SessionSidebarCoordinator)
        coordinator.reducesMotion = { false }

        func slidingRows() -> [Int] {
            (0..<outline.numberOfRows).filter {
                let animation = outline.rowView(atRow: $0, makeIfNecessary: false)?.layer?.animation(forKey: "position")
                return animation?.duration == SessionSidebarCoordinator.slideDuration
            }
        }
        #expect(slidingRows().isEmpty)
        let promoted = windowRuntime.sessions[8]
        windowRuntime.noteSessionWorked(id: promoted.id)
        fixture.probe.window.layoutIfNeeded()
        #expect(outline.row(forItem: promoted) == 4)
        #expect(slidingRows() == [4, 5, 6, 7, 8])
        fixture.probe.window.layoutIfNeeded()
        #expect(slidingRows() == [4, 5, 6, 7, 8])
    }

    @Test func aPromotionKeepsScrollPositionAndFocus() async throws {
        let fixture = SessionDetailFixture.standard(extraSessions: 12, size: CGSize(width: 900, height: 320))
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        windowRuntime.sessionPromotionEnabled = { true }
        await fixture.probe.settleConverged()
        await fixture.probe.settleConverged()
        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        let coordinator = try #require(outline.delegate as? SessionSidebarCoordinator)
        coordinator.reducesMotion = { false }
        let clip = try #require(outline.enclosingScrollView?.contentView)
        _ = fixture.probe.window.makeFirstResponder(outline)
        let top = clip.bounds.origin
        outline.scrollRowToVisible(outline.numberOfRows - 1)
        await fixture.probe.settleConverged()
        let origin = clip.bounds.origin
        #expect(origin.y > top.y, "the Sidebar did not scroll")
        #expect(fixture.probe.window.firstResponder === outline)

        let promoted = windowRuntime.sessions[14]
        windowRuntime.noteSessionWorked(id: promoted.id)
        #expect(windowRuntime.sessions[4] === promoted)
        await fixture.probe.settleConverged()
        #expect(outline.row(forItem: promoted) == 4)
        #expect(clip.bounds.origin == origin)
        #expect(fixture.probe.window.firstResponder === outline)
    }
}
