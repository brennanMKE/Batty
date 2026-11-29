// BellIntakeTestSupport.swift

import Foundation
@testable import BattyKit

@MainActor
extension AppStateStore {
    /// Rings through the production delegate entry point, with the Tab's
    /// intake wired the way `PaneView`'s `.task` wires it.
    func ringBell(in tab: TabRuntime, times: Int = 1) {
        wireBellReporting(for: tab)
        for _ in 0..<times { tab.terminalDelegate.terminalDidRingBell() }
    }

    func requestDesktopNotification(in tab: TabRuntime, title: String, body: String) {
        wireBellReporting(for: tab)
        tab.terminalDelegate.terminalDidRequestDesktopNotification(title: title, body: body)
    }

    /// Records a Bell Feed row on `tabID` directly, read or unread.
    @discardableResult
    func seedBellRow(tabID: UUID, seen: Bool = false) -> BellFeedEntry {
        bellFeed.record(BellFeedEntry(timestamp: Date(), windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: tabID, surfaceID: UUID(), message: nil, seen: seen))
    }
}
