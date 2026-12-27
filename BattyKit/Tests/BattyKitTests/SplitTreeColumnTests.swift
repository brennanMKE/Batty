// SplitTreeColumnTests.swift

import Foundation
import Observation
import Testing
@testable import BattyKit

/// Several Panes stacked on the right of one (`SplitTree.addColumn`, #1330).
@MainActor
struct SplitTreeColumnTests {
    private func tab() -> TabRuntime { TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled) }

    /// Where each Pane is, in a tree of 1 by 1.
    private func frames(_ tree: SplitTree) -> [UUID: CGRect] {
        var frames: [UUID: CGRect] = [:]
        func visit(_ node: SplitTreeNode, _ rect: CGRect) {
            switch node {
            case .leaf(let pane): frames[pane.id] = rect
            case .split(_, let direction, let ratio, let left, let right):
                let (first, second) = rect.divided(atDistance: (direction == .horizontal ? rect.width : rect.height) * ratio.value,
                                                   from: direction == .horizontal ? .minXEdge : .minYEdge)
                visit(left, first)
                visit(right, second)
            }
        }
        visit(tree.root, CGRect(x: 0, y: 0, width: 1, height: 1))
        return frames
    }

    private func isNear(_ a: CGRect?, _ b: CGRect) -> Bool {
        guard let a else { return false }
        return zip([a.minX, a.minY, a.width, a.height], [b.minX, b.minY, b.width, b.height]).allSatisfy { abs($0 - $1) < 0.0001 }
    }

    @Test func theColumnIsEvenAndInOrder() throws {
        let tree = SplitTree()
        let asking = tree.focusedPane
        let tabs = (0..<5).map { _ in tab() }
        #expect(tree.addColumn(rightOf: asking.id, panes: tabs.map { [$0] }))
        #expect(tree.allPanes.map(\.id).first == asking.id)
        #expect(tree.allPanes.dropFirst().map { $0.tabs.map(\.id) } == tabs.map { [$0.id] })
        let frames = frames(tree)
        #expect(isNear(frames[asking.id], CGRect(x: 0, y: 0, width: 0.5, height: 1)))
        for (index, pane) in tree.allPanes.dropFirst().enumerated() {
            #expect(isNear(frames[pane.id], CGRect(x: 0.5, y: 0.2 * Double(index), width: 0.5, height: 0.2)), "\(index)")
        }
    }

    @Test func theAskingPaneIsSplitOnce() throws {
        let tree = SplitTree()
        let asking = tree.focusedPane
        #expect(tree.addColumn(rightOf: asking.id, panes: [[tab()], [tab()], [tab()]]))
        guard case .split(_, .horizontal, _, .leaf(let left), let right) = tree.root else { Issue.record("not one split to the right"); return }
        #expect(left === asking)
        #expect(right.allLeafPanes.count == 3)
    }

    @Test func otherPanesStay() throws {
        let tree = SplitTree()
        let asking = tree.focusedPane
        let below = tree.splitFocusedPane(direction: .vertical)
        let hidden = tree.splitFocusedPane(direction: .vertical)
        hidden.isHidden = true
        let before = frames(tree)
        let tabs = tree.allPanes.map { $0.tabs.map(\.id) }
        #expect(tree.addColumn(rightOf: asking.id, panes: [[tab()], [tab()]]))
        let old = tree.allPanes.filter { before[$0.id] != nil }
        #expect(old.map(\.id) == [asking.id, below.id, hidden.id])
        #expect(old[1] === below && old[2] === hidden && old.map { $0.tabs.map(\.id) } == tabs)
        let after = frames(tree)
        for pane in [below, hidden] { #expect(isNear(after[pane.id], try #require(before[pane.id]))) }
    }

    @Test(arguments: [false, true])
    func focusStaysAlsoInTheAskingPane(isAskingFocused: Bool) {
        let tree = SplitTree()
        let asking = tree.focusedPane
        let other = tree.splitFocusedPane(direction: .horizontal)
        tree.focusedPaneID = isAskingFocused ? asking.id : other.id
        let focused = tree.focusedPaneID
        #expect(tree.addColumn(rightOf: asking.id, panes: [[tab()], [tab()]]))
        #expect(tree.focusedPaneID == focused)
    }

    private final class Writes {
        var count = 0

        @MainActor func watch(_ tree: SplitTree) {
            withObservationTracking { _ = tree.root } onChange: { [weak tree] in
                MainActor.assumeIsolated {
                    self.count += 1
                    if let tree { self.watch(tree) }
                }
            }
        }
    }

    @Test func theRootIsWrittenOnce() {
        let tree = SplitTree()
        let writes = Writes()
        writes.watch(tree)
        #expect(tree.addColumn(rightOf: tree.focusedPaneID, panes: (0..<4).map { _ in [tab()] }))
        #expect(writes.count == 1)
    }

    /// The row's widths are evened out, as with every split; a column around it keeps its heights.
    @Test func aColumnInsideARowOrAColumn() throws {
        let row = SplitTree()
        let first = row.focusedPane
        let last = row.splitFocusedPane(direction: .horizontal)
        #expect(row.addColumn(rightOf: first.id, panes: [[tab()], [tab()]]))
        let inRow = frames(row)
        #expect(row.allPanes.first === first && row.allPanes.last === last)
        #expect(isNear(inRow[first.id], CGRect(x: 0, y: 0, width: 1.0 / 3, height: 1)))
        #expect(isNear(inRow[row.allPanes[1].id], CGRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 0.5)))
        #expect(isNear(inRow[last.id], CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)))

        let column = SplitTree()
        let top = column.focusedPane
        let bottom = column.splitFocusedPane(direction: .vertical)
        if case .split(let id, _, _, _, _) = column.root { column.updateRatio(forSplitID: id, to: 0.7) }
        #expect(column.addColumn(rightOf: top.id, panes: [[tab()], [tab()]]))
        let inColumn = frames(column)
        #expect(isNear(inColumn[top.id], CGRect(x: 0, y: 0, width: 0.5, height: 0.7)))
        #expect(isNear(inColumn[column.allPanes[1].id], CGRect(x: 0.5, y: 0, width: 0.5, height: 0.35)))
        #expect(isNear(inColumn[bottom.id], CGRect(x: 0, y: 0.7, width: 1, height: 0.3)))
    }

    @Test func nothingChangesWithoutThePaneOrATab() {
        let tree = SplitTree()
        #expect(!tree.addColumn(rightOf: UUID(), panes: [[tab()]]))
        #expect(!tree.addColumn(rightOf: tree.focusedPaneID, panes: []))
        #expect(!tree.addColumn(rightOf: tree.focusedPaneID, panes: [[tab()], []]))
        #expect(tree.allPanes.count == 1)
    }
}
