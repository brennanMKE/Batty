// LayoutPresetPaneTests.swift

import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Each layout preset, applied to a Session that is drawn: its Panes are where
/// the picker's thumbnail shows them.
@MainActor
struct LayoutPresetPaneTests {
    @Test(arguments: PaneLayout.allCases)
    func everyPresetDrawsItsPanesWhereTheThumbnailShowsThem(layout: PaneLayout) async throws {
        let session = AppStateStore().sessions[0]
        let size = CGSize(width: 1200, height: 800), windowID = WindowID()
        let probe = LayoutConvergenceProbe(
            SplitContainerView(tree: session.tree)
                .coordinateSpace(name: "session")
                .environment(\.paneFrameTracker, session.paneFrames)
                .environment(\.windowID, windowID)
                .frame(width: size.width, height: size.height),
            size: size)
        defer {
            for tab in session.tree.allPanes.flatMap(\.tabs) { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
            TerminalHostStore.shared.releaseHost(forWindowID: windowID)
            probe.tearDown()
        }
        await probe.settleConverged()
        let first = session.tree.focusedPane.id, tabs = session.tree.focusedPane.tabs.map(\.id)
        layout.apply(to: session.tree)
        #expect(session.tree.allPanes.count == layout.paneCount)
        #expect(session.tree.allPanes.first { $0.id == first }?.tabs.map(\.id) == tabs, "the Pane or the shell that was there is gone")

        func matches() -> Bool {
            let drawn = Array(session.paneFrames.frames.values)
            return drawn.count == layout.layoutPanes.count && layout.layoutPanes.allSatisfy { pane in
                drawn.contains { frame in
                    abs(frame.minX - pane.frame.minX * size.width) < 12 && abs(frame.maxX - pane.frame.maxX * size.width) < 12
                        && abs(frame.minY - pane.frame.minY * size.height) < 12 && abs(frame.maxY - pane.frame.maxY * size.height) < 12
                }
            }
        }
        await probe.pump(until: matches, maxTurns: 100)
        #expect(matches(), "\(session.paneFrames.frames.values)")
    }
}
