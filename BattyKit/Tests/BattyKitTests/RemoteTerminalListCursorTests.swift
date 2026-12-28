// RemoteTerminalListCursorTests.swift

@testable import BattyKit
import Testing

/// The arrows' stops and the selection of the Remote Terminals list.
struct RemoteTerminalListCursorTests {
    private typealias Selection = RemoteTerminalListCursor.Selection

    private static func cursor(collapsed: Set<RemoteTerminalSection> = [], connected: [String] = ["a", "b"], disconnected: [String] = ["c", "d"],
                               isSearching: Bool = false) -> RemoteTerminalListCursor {
        RemoteTerminalListCursor(sections: [
            .init(section: .connected, rows: connected, isCollapsed: collapsed.contains(.connected)),
            .init(section: .disconnected, rows: disconnected, isCollapsed: collapsed.contains(.disconnected)),
        ], isSearching: isSearching)
    }

    /// Where `count` presses lead, one after the other.
    private static func walk(_ cursor: RemoteTerminalListCursor, from start: Selection? = nil, down: Bool = true, _ count: Int) -> [Selection?] {
        var selection = start
        return (0..<count).map { _ in
            selection = cursor.next(from: selection, down: down)
            return selection
        }
    }

    @Test func arrowsGoOverAllRows() {
        #expect(Self.walk(Self.cursor(), 5) == [.row("a"), .row("b"), .row("c"), .row("d"), .row("d")])
        #expect(Self.walk(Self.cursor(), down: false, 5) == [.row("d"), .row("c"), .row("b"), .row("a"), .row("a")])
        #expect(RemoteTerminalListCursor(sections: []).next(from: nil, down: true) == nil)
    }

    @Test func arrowsSkipCollapsedRows() {
        #expect(Self.walk(Self.cursor(collapsed: [.connected]), 3) == [.header(.connected), .row("c"), .row("d")])
        #expect(Self.walk(Self.cursor(collapsed: [.disconnected]), 4) == [.row("a"), .row("b"), .header(.disconnected), .header(.disconnected)])
    }

    @Test func aCollapsedHeaderIsOneStop() {
        let both = Self.cursor(collapsed: [.connected, .disconnected])
        #expect(both.stops == [.header(.connected), .header(.disconnected)])
        #expect(Self.walk(both, 3) == [.header(.connected), .header(.disconnected), .header(.disconnected)])
        #expect(!Self.cursor().stops.contains(.header(.connected)))
    }

    @Test func collapsingSelectsTheHeader() {
        #expect(Self.cursor().selection(.row("c"), collapsing: .disconnected) == .header(.disconnected))
        #expect(Self.cursor().selection(nil, collapsing: .disconnected) == nil)
    }

    @Test func collapsingTheOtherSectionKeepsTheRow() {
        #expect(Self.cursor().selection(.row("c"), collapsing: .connected) == .row("c"))
        #expect(Self.cursor(collapsed: [.connected]).current(.row("c")) == .row("c"))
    }

    /// ↓ goes to its first row, ↑ to what is above it.
    @Test func openingKeepsTheHeader() {
        let open = Self.cursor()
        #expect(open.current(.header(.disconnected)) == .header(.disconnected))
        #expect(open.next(from: .header(.disconnected), down: true) == .row("c"))
        #expect(open.next(from: .header(.disconnected), down: false) == .row("b"))
        #expect(open.next(from: .header(.connected), down: false) == .header(.connected))
        #expect(open.section(of: .header(.disconnected)) == .disconnected)
    }

    @Test func aRowThatMovesStaysSelected() {
        let moved = Self.cursor(connected: ["a", "b", "c"], disconnected: ["d"])
        #expect(moved.current(.row("c")) == .row("c"))
        #expect(moved.section(of: .row("c")) == .connected)
        #expect(moved.next(from: .row("c"), down: false) == .row("b"))
    }

    @Test func aRowThatMovesIntoACollapsedSectionIsNotActedOn() {
        let moved = Self.cursor(collapsed: [.connected], connected: ["a", "b", "c"], disconnected: ["d"])
        #expect(moved.current(.row("c")) == nil)
        #expect(moved.section(of: .row("c")) == nil)
        #expect(moved.next(from: .row("c"), down: true) == .header(.connected), "as with nothing selected")
        #expect(Self.cursor().current(.row("gone")) == nil)
    }

    @Test func clearingASearchSelectsTheHeaderOfAHiddenRow() {
        let after = Self.cursor(collapsed: [.disconnected])
        #expect(after.selectionAfterSearch(.row("c")) == .header(.disconnected))
        #expect(after.selectionAfterSearch(.row("a")) == .row("a"))
        #expect(after.selectionAfterSearch(nil) == nil)
    }

    @Test func aSearchHasNoHeaderToSelect() {
        #expect(Self.cursor(isSearching: true).current(.header(.connected)) == nil)
    }
}
