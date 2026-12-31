// PaneHideTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

// MARK: - Helpers shared across tests

// Walk the tree to compute the rendered fraction for a leaf pane, following
// the layout: a side that is entirely hidden gets nothing, the other everything.
// Returns nil if paneID is not in the subtree.
private func fraction(of paneID: UUID, in node: SplitTreeNode, available: Double = 1.0) -> Double? {
    switch node {
    case .leaf(let pane):
        return pane.id == paneID ? available : nil
    case .split(_, _, let ratio, let left, let right):
        let leftShare = left.isEntirelyHidden ? 0.0 : right.isEntirelyHidden ? 1.0 : ratio.value
        return fraction(of: paneID, in: left, available: available * leftShare)
            ?? fraction(of: paneID, in: right, available: available * (1.0 - leftShare))
    }
}

private func isApprox(_ a: Double, _ b: Double, tolerance: Double = 1e-9) -> Bool {
    abs(a - b) < tolerance
}

// MARK: - PaneHideTests

@MainActor
struct PaneHideTests {

    // MARK: 1. Pane value-type Codable round-trip

    @Test func paneValueTypeCodableRoundTrip() throws {
        let id = UUID()
        let pane = Pane(id: id, isHidden: true)
        let data = try JSONEncoder().encode(pane)
        let decoded = try JSONDecoder().decode(Pane.self, from: data)
        #expect(decoded.id == id)
        #expect(decoded.isHidden == true)
    }

    @Test func paneValueTypeDefaultIsNotHidden() throws {
        let pane = Pane()
        #expect(pane.isHidden == false)
        let data = try JSONEncoder().encode(pane)
        let decoded = try JSONDecoder().decode(Pane.self, from: data)
        #expect(decoded.isHidden == false)
    }

    @Test func paneRuntimeSnapshotRoundTrip() throws {
        let runtime = PaneRuntime(isHidden: true)
        let snap = runtime.snapshot()
        #expect(snap.id == runtime.id)
        #expect(snap.isHidden == true)
        let data = try JSONEncoder().encode(snap)
        let decoded = try JSONDecoder().decode(Pane.self, from: data)
        #expect(decoded.id == runtime.id)
        #expect(decoded.isHidden == true)
    }

    // MARK: 2. Equalization counts visible panes only

    /// Hide one of two panes, split the visible one → the two visible panes
    /// each get 1/2 ratio, not 1/3. Without the fix they each got 1/3 because
    /// the hidden pane was still counted.
    @Test func equalizationSkipsHiddenPanesTwoVisible() {
        let tree = SplitTree()
        let paneA = tree.focusedPane

        // Two horizontal panes: A | B
        let paneB = tree.splitFocusedPane(direction: .horizontal)

        // Hide B
        paneB.isHidden = true

        // Split A → C (horizontal). Chain: A | C | B(hidden).
        tree.focusedPaneID = paneA.id
        let paneC = tree.splitFocusedPane(direction: .horizontal)

        // With visible-only equalization: A and C each 1/2 (2 visible units).
        // Without fix: 3 total units → each 1/3.
        #expect(isApprox(fraction(of: paneA.id, in: tree.root)!, 0.5))
        #expect(isApprox(fraction(of: paneC.id, in: tree.root)!, 0.5))
        // Hidden B gets no space.
        #expect((fraction(of: paneB.id, in: tree.root) ?? 0.0) < 0.01)
    }

    /// Three horizontal panes, hide one, split one of the remaining two.
    /// The three visible panes should each get 1/3, not 1/4.
    @Test func equalizationSkipsHiddenPaneThreeVisible() {
        let tree = SplitTree()
        let paneA = tree.focusedPane

        // Three horizontal panes: A | B | C
        let paneB = tree.splitFocusedPane(direction: .horizontal)
        tree.focusedPaneID = paneB.id
        let paneC = tree.splitFocusedPane(direction: .horizontal)

        // Hide C
        paneC.isHidden = true

        // Split A → D. Visible: A, B, D. Hidden: C.
        tree.focusedPaneID = paneA.id
        let paneD = tree.splitFocusedPane(direction: .horizontal)

        let fracA = fraction(of: paneA.id, in: tree.root)!
        let fracB = fraction(of: paneB.id, in: tree.root)!
        let fracD = fraction(of: paneD.id, in: tree.root)!

        // Each of the 3 visible panes should get 1/3.
        #expect(isApprox(fracA, 1.0 / 3.0, tolerance: 1e-9))
        #expect(isApprox(fracB, 1.0 / 3.0, tolerance: 1e-9))
        #expect(isApprox(fracD, 1.0 / 3.0, tolerance: 1e-9))
        // Hidden C gets no space.
        #expect((fraction(of: paneC.id, in: tree.root) ?? 0.0) < 0.01)
    }

    // MARK: 3. Focus moves off a hidden pane

    @Test func focusMovesOffHiddenPaneViaWindowRuntime() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind

        // Add a second pane
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        // Focus A
        session.tree.focusedPaneID = paneA.id
        #expect(session.tree.focusedPaneID == paneA.id)

        // Hide A (the focused pane) via store
        store.hidePane(id: paneA.id)

        // Focus should have moved to B
        #expect(session.tree.focusedPaneID == paneB.id)
        #expect(paneA.isHidden == true)
    }

    @Test func focusMovesOffHiddenPaneViaWindowRuntimeDirect() {
        let bellFeed = BellFeedStore()
        let nameCache = SessionNameCache()
        let window = WindowRuntime(bellFeed: bellFeed, nameCache: nameCache)
        let session = window.sessions.first!
        let paneA = session.focusedPaneAnyKind

        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        session.tree.focusedPaneID = paneB.id
        #expect(session.tree.focusedPaneID == paneB.id)

        // Hide B (the focused pane)
        window.hidePane(id: paneB.id)

        // Focus should have moved to A
        #expect(session.tree.focusedPaneID == paneA.id)
        #expect(paneB.isHidden == true)
    }

    @Test func hidingUnfocusedPaneLeavesFocusUnchanged() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind

        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        // Focus A (not B)
        session.tree.focusedPaneID = paneA.id

        // Hide B (not the focused pane)
        store.hidePane(id: paneB.id)

        // Focus should still be on A
        #expect(session.tree.focusedPaneID == paneA.id)
        #expect(paneB.isHidden == true)
    }

    @Test func hidingThePaneReturnsToThePreviousOne() throws {
        let window = AppStateStore().windows[0]
        let tree = try #require(window.selectedSession).tree
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: paneA)
        let paneC = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: paneB)

        window.hidePane(id: paneC.id)

        #expect(tree.focusedPaneID == paneB.id, "focus must go back to B, not to the first Pane")
    }

    @Test func hidingWithNoHistoryGoesToTheNeighbour() {
        let first = PaneRuntime()
        let neighbour = PaneRuntime()
        let focused = PaneRuntime()
        let tree = SplitTree(root: .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5),
            left: .leaf(first),
            right: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(neighbour), right: .leaf(focused))
        ))
        let window = WindowRuntime(
            sessions: [SessionRuntime(tree: tree)],
            bellFeed: BellFeedStore(),
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero)
        )
        tree.focusedPaneID = focused.id
        #expect(tree.focusHistory == [focused.id])

        window.hidePane(id: focused.id)

        #expect(focused.isHidden)
        #expect(tree.focusedPaneID == neighbour.id)
    }

    @Test func hidingSkipsAHiddenPaneInTheHistory() throws {
        let window = AppStateStore().windows[0]
        let tree = try #require(window.selectedSession).tree
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: paneA)
        let paneC = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: paneB)
        let paneD = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: paneC)
        for pane in [paneC, paneD, paneB, paneA] { tree.focusedPaneID = pane.id }
        window.hidePane(id: paneB.id)

        window.hidePane(id: paneA.id)

        #expect(tree.focusedPaneID == paneD.id,
                "B was used last but is hidden, and C is only the neighbour, so focus goes to D")
    }

    // MARK: 4. jumpToBellEntry un-hides a hidden pane

    @Test func jumpToBellEntryUnhidesHiddenPane() {
        let bellFeed = BellFeedStore()
        let nameCache = SessionNameCache()
        let window = WindowRuntime(bellFeed: bellFeed, nameCache: nameCache)
        let session = window.sessions.first!
        let paneA = session.focusedPaneAnyKind

        let paneB = session.tree.splitFocusedPane(direction: .horizontal)

        // Hide paneB
        window.hidePane(id: paneB.id)
        #expect(paneB.isHidden == true)
        #expect(session.tree.focusedPaneID == paneA.id)

        // Create a bell entry pointing at paneB
        let tabB = paneB.activeTab!
        let entry = BellFeedEntry(
            timestamp: Date(),
            windowID: window.id.value,
            sessionID: session.id,
            paneID: paneB.id,
            tabID: tabB.id,
            surfaceID: UUID(),
            message: nil,
            seen: false
        )

        // Jump to the bell entry
        window.jumpToBellEntry(entry)

        // paneB should now be visible and focused
        #expect(paneB.isHidden == false)
        #expect(session.tree.focusedPaneID == paneB.id)
        #expect(paneB.activeTabID == tabB.id)
    }

    // MARK: 5. Cannot hide the last visible pane

    @Test func cannotHideLastVisiblePane() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind

        // Only one pane — hiding must be a no-op
        store.hidePane(id: paneA.id)
        #expect(paneA.isHidden == false)
    }

    @Test func cannotHideLastVisiblePaneWhenOthersAreHidden() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind

        // Add paneB, hide paneA (now B is the only visible pane)
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        _ = paneB  // used below
        store.hidePane(id: paneA.id)
        #expect(paneA.isHidden == true)

        // Now paneB is the last visible pane — hiding it must be refused
        store.hidePane(id: paneB.id)
        #expect(paneB.isHidden == false)
    }

    @Test func windowRuntimeRefusesHidingLastVisiblePane() {
        let bellFeed = BellFeedStore()
        let nameCache = SessionNameCache()
        let window = WindowRuntime(bellFeed: bellFeed, nameCache: nameCache)
        let session = window.sessions.first!
        let paneA = session.focusedPaneAnyKind

        // One pane — refuse
        window.hidePane(id: paneA.id)
        #expect(paneA.isHidden == false)

        // Add a sibling and hide paneA
        let paneB = session.tree.splitFocusedPane(direction: .horizontal)
        window.hidePane(id: paneA.id)
        #expect(paneA.isHidden == true)

        // paneB is last visible — refuse
        window.hidePane(id: paneB.id)
        #expect(paneB.isHidden == false)
    }

    // MARK: 6. isEntirelyHidden helper

    @Test func isEntirelyHiddenForSingleHiddenLeaf() {
        let pane = PaneRuntime(isHidden: true)
        let node = SplitTreeNode.leaf(pane)
        #expect(node.isEntirelyHidden == true)
    }

    @Test func isEntirelyHiddenForSingleVisibleLeaf() {
        let pane = PaneRuntime()
        let node = SplitTreeNode.leaf(pane)
        #expect(node.isEntirelyHidden == false)
    }

    @Test func isEntirelyHiddenForSplitWithMixedVisibility() {
        let hiddenPane = PaneRuntime(isHidden: true)
        let visiblePane = PaneRuntime()
        let node = SplitTreeNode.split(
            id: UUID(),
            direction: .horizontal,
            ratio: SplitRatio(0.5),
            left: .leaf(hiddenPane),
            right: .leaf(visiblePane)
        )
        #expect(node.isEntirelyHidden == false)
    }

    @Test func isEntirelyHiddenForSplitWithAllHidden() {
        let paneA = PaneRuntime(isHidden: true)
        let paneB = PaneRuntime(isHidden: true)
        let node = SplitTreeNode.split(
            id: UUID(),
            direction: .horizontal,
            ratio: SplitRatio(0.5),
            left: .leaf(paneA),
            right: .leaf(paneB)
        )
        #expect(node.isEntirelyHidden == true)
    }

    // MARK: 7. visiblePanes on SplitTree

    @Test func visiblePanesExcludesHiddenPanes() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)

        #expect(tree.visiblePanes.count == 2)

        paneB.isHidden = true
        #expect(tree.visiblePanes.count == 1)
        #expect(tree.visiblePanes.first?.id == paneA.id)

        paneB.isHidden = false
        #expect(tree.visiblePanes.count == 2)
    }

    // MARK: 8. showPane restores visibility

    @Test func showPaneRestoresVisibility() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind
        _ = session.tree.splitFocusedPane(direction: .horizontal)

        store.hidePane(id: paneA.id)
        #expect(paneA.isHidden == true)

        store.showPane(id: paneA.id)
        #expect(paneA.isHidden == false)
    }

    // MARK: 9. TerminalHostStore shown state is driven on hide and show

    /// `hidePane` marks every Tab in the Pane not shown in `TerminalHostStore`
    /// (which hides its `AppTerminalView`) even though the
    /// `TerminalPlaceholderView` unmounts while the Pane is hidden, and forgets
    /// the reported frame so the remount reports a fresh one (#0605).
    @Test func hidePaneDrivesHostStoreShownState() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind
        _ = session.tree.splitFocusedPane(direction: .horizontal)

        let hostStore = TerminalHostStore.shared
        let tabAID = paneA.activeTabID
        defer {
            for pane in session.tree.allPanes {
                for tab in pane.tabs { hostStore.releaseTerminalView(forTabID: tab.id) }
            }
        }

        hostStore.reportFrame(NSRect(x: 0, y: 0, width: 400, height: 300), forTabID: tabAID)
        #expect(hostStore.isTabShown(tabAID))
        #expect(hostStore.reportedFrame(forTabID: tabAID) != nil)

        store.hidePane(id: paneA.id)
        #expect(paneA.isHidden == true)

        for tab in paneA.tabs {
            #expect(!hostStore.isTabShown(tab.id))
            #expect(hostStore.reportedFrame(forTabID: tab.id) == nil)
        }
    }

    /// `showPane` marks the active Tab shown again, in the action. The view is
    /// revealed by the remounted placeholder's first frame, which this
    /// headless test has none of, so no frame is recorded yet.
    @Test func showPaneMarksTheActiveTabShownAndWaitsForAFrame() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let paneA = session.focusedPaneAnyKind
        _ = session.tree.splitFocusedPane(direction: .horizontal)

        let hostStore = TerminalHostStore.shared
        let tabAID = paneA.activeTabID
        defer {
            for pane in session.tree.allPanes {
                for tab in pane.tabs { hostStore.releaseTerminalView(forTabID: tab.id) }
            }
        }

        hostStore.reportFrame(NSRect(x: 0, y: 0, width: 400, height: 300), forTabID: tabAID)
        store.hidePane(id: paneA.id)
        #expect(!hostStore.isTabShown(tabAID))

        store.showPane(id: paneA.id)
        #expect(paneA.isHidden == false)
        #expect(hostStore.isTabShown(tabAID))
        #expect(hostStore.reportedFrame(forTabID: tabAID) == nil)
    }

    /// The number that tells a Pane's views to report again (#1319).
    @Test func hidingAndShowingChangeTheArrangement() throws {
        let store = AppStateStore()
        let tree = store.sessions[0].tree
        let pane = tree.focusedPane
        let other = tree.splitFocusedPane(direction: .horizontal)
        defer { for tab in pane.tabs + other.tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) } }

        var last = tree.arrangement
        func isAnotherArrangement() -> Bool {
            defer { last = tree.arrangement }
            return tree.arrangement > last
        }
        store.hidePane(id: pane.id)
        #expect(isAnotherArrangement())
        store.hidePane(id: pane.id)
        store.hidePane(id: other.id)
        #expect(!isAnotherArrangement(), "a refused hide")
        store.showPane(id: pane.id)
        #expect(isAnotherArrangement())
        store.showPane(id: pane.id)
        #expect(!isAnotherArrangement(), "it was shown already")

        guard case .split(let id, _, _, _, _) = tree.root else { throw CancellationError() }
        tree.updateRatio(forSplitID: id, to: 0.3)
        tree.focusedPaneID = other.id
        #expect(!isAnotherArrangement(), "a moved divider or focus")
        tree.swapPanes(id: pane.id, with: other.id)
        #expect(isAnotherArrangement())
    }

    // MARK: 10. Non-terminal pane hide must not leak a placement (#0315 review round 1, finding 1)

    /// A non-terminal pane's `tabs` holds one structural placeholder
    /// `TabRuntime` that never mounts a `TerminalPlaceholderView`, so it
    /// never registers a `TerminalHostStore.terminalViews` entry.
    /// `hidePane`'s per-tab loop is kind-gated and must skip it, so no shown
    /// or frame entry is recorded for a Tab that never has a terminal view
    /// (the #0285 unbounded-growth class).
    @Test func hidingANonTerminalPaneDoesNotLeakATerminalHostStorePlacement() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` avoids constructing a real `GitStatusPaneContent` (and its real `FSEventStream`) as a side effect of this test's setup -- any non-terminal kind would do, and #0313's injectable-factory seam is the correct way to keep one inert, not swapping to a conformer-less kind (review round 3: that just moves the hazard onto whichever kind is picked next).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)!
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(nonTerminalPane.content == nil)

        let hostStore = TerminalHostStore.shared
        let phantomTabID = nonTerminalPane.activeTabID
        #expect(hostStore.placement(forTabID: phantomTabID) == nil)

        store.hidePane(id: nonTerminalPane.id)

        #expect(nonTerminalPane.isHidden == true)
        #expect(hostStore.placement(forTabID: phantomTabID) == nil)
    }

    // MARK: 11. allPanes vs. visiblePanes pairing (#0362 test gap)

    /// #0362: the Session-level Pane count disagreed with what was visible
    /// on screen. `visiblePanesExcludesHiddenPanes` above only ever checks
    /// `visiblePanes.count`; pairing it with `allPanes.count` in the same
    /// assertions is the shape that would pin a "count says N, screen shows
    /// fewer" bug. Hiding must never change the total -- only the visible
    /// subset shrinks and later restores.
    @Test func hidingAndUnhidingPaneKeepsAllPanesCountConstant() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)

        #expect(tree.allPanes.count == 2)
        #expect(tree.visiblePanes.count == 2)

        paneB.isHidden = true
        #expect(tree.allPanes.count == 2)
        #expect(tree.visiblePanes.count == 1)
        #expect(tree.visiblePanes.first?.id == paneA.id)

        paneB.isHidden = false
        #expect(tree.allPanes.count == 2)
        #expect(tree.visiblePanes.count == 2)
    }

    // MARK: 12. Closing a Pane decrements allPanes.count (#0362 test gap)

    /// #0362 Notes hypothesis 4 ("a close path removes the view but leaves
    /// the node in the Split tree") was ruled out by inspection of
    /// `SplitTree.removePane`/`SplitTreeNode.removingPane`; this pins that
    /// finding as a regression test. No stale node should survive a close,
    /// and `allPanes.count` must drop with it.
    @Test func closingPaneDecrementsAllPanesCountWithNoStaleNode() {
        let tree = SplitTree()
        let paneA = tree.focusedPane
        let paneB = tree.splitFocusedPane(direction: .horizontal)

        #expect(tree.allPanes.count == 2)
        #expect(tree.visiblePanes.count == 2)

        let becameEmpty = tree.removePane(id: paneB.id)

        #expect(becameEmpty == false)
        #expect(tree.allPanes.count == 1)
        #expect(tree.visiblePanes.count == 1)
        #expect(tree.allPanes.first?.id == paneA.id)
        #expect(tree.root.contains(paneID: paneB.id) == false)
    }

    // MARK: 13. Non-terminal Pane is counted in allPanes (#0362 test gap)

    /// Pins the invariant #0362 turns on: `SplitTree`'s pane counts are
    /// deliberately kind-blind. `allPanes`/`visiblePanes` count every Pane
    /// regardless of `kind` -- #0315 kind-gated only *tab*-level counts (see
    /// the "Ruled out" reasoning in `issues/0362.md`). This fixture builds
    /// one terminal Pane plus one `.gitStatus` Pane and asserts 2, not the
    /// issue's reported "3" -- that figure describes the user's Session, not
    /// this test. Only the tree primitives are pinned here; whether the
    /// display sites that read them (`SessionSidebarView`'s listing, `batty
    /// list`'s `panes=`) should also stay kind-blind is #0362's open
    /// question.
    @Test func nonTerminalPaneIsCountedInAllPanes() {
        let store = AppStateStore()
        let session = store.sessions.first!
        let terminalPane = session.focusedPaneAnyKind

        // `contentFactory: { _ in nil }` avoids constructing a real
        // `GitStatusPaneContent` (and its real `FSEventStream`) as a side
        // effect of this test's setup -- see test 10 above for why that
        // matters. The pane's counted-ness is what's under test, not its
        // content lifecycle.
        let nonTerminalPane = session.tree.splitPane(
            id: terminalPane.id,
            direction: .horizontal,
            kind: .gitStatus,
            contentFactory: { _ in nil },
            isSessionSelected: true
        )!

        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (test 10's own precedent, from #0315 review round 3: "the suite
        // will still pass if you miss one").
        #expect(nonTerminalPane.content == nil)
        #expect(nonTerminalPane.kind == .gitStatus)
        #expect(session.tree.allPanes.count == 2)
        #expect(session.tree.visiblePanes.count == 2)
        #expect(session.tree.allPanes.contains { $0.id == nonTerminalPane.id })
    }
}
