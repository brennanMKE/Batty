// FrameReports.swift

import Foundation
@testable import BattyKit

/// Reports for tests in which the arrangement of the Panes never changes. The
/// app has no such form: a report that leaves its number out is ignored after
/// the first change, and a terminal can then stay hidden (#1319).
extension TerminalHostStore {
    func reportFrame(_ frame: CGRect, forTabID id: UUID) {
        reportFrame(frame, forTabID: id, arrangement: 0)
    }
}

extension PaneFrameTracker {
    func record(_ frame: CGRect, for paneID: UUID, owner: UUID) {
        record(frame, for: paneID, arrangement: 0, owner: owner)
    }
}
