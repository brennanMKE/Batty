// RemoteTerminalOrderTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteTerminalOrderTests {
    private func terminal(_ id: String, _ lastOutput: TimeInterval, state: TerminalState = .running) -> TerminalInfo {
        RemoteTerminalListModelFixtures.terminal(id, state: state, lastOutput: lastOutput)
    }

    @Test func rowsKeepTheirPlacesBetweenLooks() {
        var order = RemoteTerminalOrder()
        order.note([terminal("a", -10), terminal("b", -20)], looksAgain: true)
        let later = [terminal("a", -10), terminal("b", -1)]
        order.note(later, looksAgain: false)
        #expect(order.sorted(later).map(\.id) == ["a", "b"])
        order.note(later, looksAgain: true)
        #expect(order.sorted(later).map(\.id) == ["b", "a"])
    }

    @Test func aNewRowGoesWhereItBelongs() {
        var order = RemoteTerminalOrder()
        order.note([terminal("a", -10), terminal("b", -20)], looksAgain: true)
        let list = [terminal("a", -2), terminal("b", -1), terminal("new", -15), terminal("newest", 0)]
        order.note(list, looksAgain: false)
        #expect(order.sorted(list).map(\.id) == ["newest", "a", "new", "b"])
    }

    @Test func anEndedRowLeavesTheRunningOnes() {
        var order = RemoteTerminalOrder()
        order.note([terminal("a", -10), terminal("b", -20)], looksAgain: true)
        let list = [terminal("a", -10, state: .exited(code: 0)), terminal("b", -20)]
        order.note(list, looksAgain: false)
        #expect(order.sorted(list).map(\.id) == ["b", "a"])
    }

    private func named(_ id: String, _ title: String) -> TerminalInfo {
        var terminal = terminal(id, -10)
        terminal.title = title
        return terminal
    }

    /// `renames` is off while a list is open.
    @Test func aNewTitleDoesNotMoveARowWhileAListIsOpen() {
        var order = RemoteTerminalOrder()
        order.note([named("a", "one"), named("b", "two")], looksAgain: true)
        let later = [named("a", "zebra"), named("b", "two"), named("new", "three")]
        order.note(later, looksAgain: true, renames: false)
        #expect(later.map(order.name(of:)) == ["one", "two", "three"])
    }

    @Test func aClosedListTakesTheNewName() {
        var order = RemoteTerminalOrder()
        order.note([named("a", "one")], looksAgain: true)
        order.note([named("a", "zebra")], looksAgain: false, renames: true)
        #expect(order.name(of: named("a", "later")) == "zebra")
    }

    /// Nothing is written for a list that says the same.
    @Test func anEqualListChangesNothing() {
        var order = RemoteTerminalOrder()
        let list = [terminal("a", -10), terminal("b", -20)]
        order.note(list, looksAgain: true)
        let before = order
        order.note(list, looksAgain: true)
        order.note(list, looksAgain: false)
        #expect(order == before)
    }
}
