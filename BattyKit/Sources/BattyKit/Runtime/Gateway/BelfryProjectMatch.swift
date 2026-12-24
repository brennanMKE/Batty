// BelfryProjectMatch.swift

import BelfryProtocol
import Foundation

/// Which terminals of a Belfry server are a Project's. Pure.
nonisolated enum BelfryProjectMatch {
    /// How many of `terminals` run and carry the Project's id, by Batty's or
    /// Belfry's label and in any case. Only labels that may give a terminal a
    /// place in a Project count (`TerminalInfo.placementLabels`).
    static func running(_ terminals: [TerminalInfo], projectID: UUID) -> Int {
        terminals.count { $0.state == .running && ProjectRuns.isLabelled($0.placementLabels, for: projectID.uuidString) }
    }
}
