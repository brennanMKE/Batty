// RemoteServerModes.swift

import BelfryProtocol
import Foundation
import HostProtocol

/// What a server says about a terminal's modes at the start of a reply that
/// lost older output.
///
/// A server that follows modes may have the terminal from one that didn't
/// (an update hands over running terminals). Then it knows only what was set
/// since, and doesn't say so. Such a word adds modes and takes none away: a
/// paste mark too many is better than a paste sent line by line.
nonisolated struct RemoteServerModes: Equatable {
    /// The escape sequences for the modes that are on; empty when none is.
    var named: String
    /// Every mode that isn't named is off.
    var isComplete: Bool

    /// `fromStart`: a server followed this terminal's modes from its first
    /// byte. `tellsSilence`: this one follows modes, and what it says comes
    /// through, so silence means that none is on.
    /// Nil when the reply continues what this Mac has, whose modes are the
    /// newer ones, and when silence says nothing.
    init?(_ position: ReplayPosition?, fromStart: Bool, tellsSilence: Bool) {
        guard let position, position.truncated else { return nil }
        if let restore = position.restore {
            named = restore
            isComplete = fromStart || restore.isEmpty
        } else {
            guard fromStart, tellsSilence else { return nil }
            named = ""
            isComplete = true
        }
    }

    /// The modes at `start`, for a reply that ends at `end`. Nil when what is
    /// `known` counts more: it is from within the reply, and this isn't complete.
    func tracker(at start: UInt64, end: UInt64, known: OutputModeTracker?) -> OutputModeTracker? {
        // Past the end it is from another count.
        let known = known.flatMap { $0.position <= end ? $0 : nil }
        if isComplete { return OutputModeTracker(named: named, at: start, known: known) }
        if let known, known.position >= start { return nil }
        return OutputModeTracker(adding: named, at: start, to: known ?? OutputModeTracker())
    }
}
