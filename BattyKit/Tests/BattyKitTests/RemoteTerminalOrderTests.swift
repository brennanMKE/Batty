// RemoteTerminalOrderTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteTerminalOrderTests {
    private func terminal(_ id: String, _ lastOutput: TimeInterval, state: TerminalState = .running) -> TerminalInfo {
        RemoteTerminalListModelTests.terminal(id, state: state, lastOutput: lastOutput)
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
