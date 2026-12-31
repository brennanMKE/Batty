// GatewayRunCallFixtures.swift

@testable import BattyGatewayCore
@testable import BattyKit
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

nonisolated enum GatewayRunCallFixtures {
    static let project = "0b8f3c1e-6a55-4c0e-9d0c-3f5a7c1b2d4e"
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static let run = RunStatus(
        id: "r1", projectId: GatewayRunCallFixtures.project, state: .running, membersRevision: 3,
        snapshot: RunSnapshotSummary(name: "Web", color: "#336699", icon: RunIcon(symbol: "bell"), folder: "/srv", tabs: 2),
        slots: [RunSlot(slot: "s1", terminal: "t1", state: .running, title: "Server", creator: .device(name: "Batty", keyHash: "cc33"), command: "make serve"),
                RunSlot(slot: "s2", state: .exited, exitCode: 2, visible: false)],
        connected: [RunConnection(controlledBy: .device(name: "Batty", keyHash: "cc33"), name: "Batty", slots: ["s1"])],
        arrangement: "[]", arrangementRevision: 4, startedAt: GatewayRunCallFixtures.date, startedBy: .device(name: "Batty", keyHash: "cc33"))

    static let summary = RunSummary(id: "r1", projectId: GatewayRunCallFixtures.project, name: "Web", state: .lost, members: RunMemberCounts(total: 2, running: 1, exited: 1),
                                    membersRevision: 3, arrangementRevision: 4, lastConnectedAt: GatewayRunCallFixtures.date)

    static let ended = RunEndResponse(state: .running, membersRevision: 5,
                                      results: [RunEndResult(slot: "s1", terminal: "t1", outcome: RunEndResult.refused, error: ErrorBody(error: "no", code: "not_permitted"))],
                                      remaining: ["s1"])
}
