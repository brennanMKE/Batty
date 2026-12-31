// BelfryLocalStatusFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Darwin
import Foundation

nonisolated enum BelfryLocalStatusFixtures {
    static func report(keyHash: String?, key: Bool = true) -> BelfryStatusReport {
        BelfryStatusReport(
            variant: "beta", name: "gordon", pid: 1, startedAt: Date(timeIntervalSince1970: 0), uptimeSeconds: 1,
            ports: .init(web: nil, tailnet: nil, api: 7632, socket: "/tmp/s"),
            key: key ? .init(pinPrefix: "aa11", protection: "software", keyHash: keyHash) : nil,
            terminals: .init(running: 0, ended: 0, runningByPurpose: [:]),
            limits: .init(server: ServerUsage(active: 0, limit: 64), activePerCreator: 16, agentPerCreator: 16,
                          createsPerMinute: 30, serverCreatesPerMinute: 60, observersPerTerminal: 8),
            devices: nil, pairing: nil, account: .init(enabled: false))
    }
}
