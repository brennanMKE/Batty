// RunningProjectRowFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation

enum RunningProjectRowFixtures {
    static let id = "6f1c1d2a-6e43-4c49-9c1b-8f6a3c2e4b10"

    static func run(_ id: String = RunningProjectRowFixtures.id, run: String = "run", name: String = "Batty", color: String? = nil, icon: RunIcon? = nil, state: RunState = .running,
                    running: Int = 2, connected: [RunConnection]? = nil) -> RunSummary {
        RunSummary(id: run, projectId: id, name: name, color: color, icon: icon, state: state, members: RunMemberCounts(total: max(running, 0) + 1, running: running, exited: 1),
                   membersRevision: 1, arrangementRevision: 1, connected: connected)
    }
}
