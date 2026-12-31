// RemoteAgentTerminalFixtures.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol

/// Agent terminals (#0854): the labels `remote open --name` writes, and
/// what the Tab, menus, list and End do with them.
nonisolated enum AgentTerminalFixture {
    static let labels = RemoteAgentLabels(name: "ios-build", reason: "Run the iOS build while I keep editing", agent: "claude")

    static func info(_ id: String = "t1", creatorOnly: Bool = false, controller: String? = nil, observers: Int = 0,
                     labels: [String: String] = ["batty.name": "ios-build", "batty.reason": "Run the iOS build while I keep editing", "batty.agent": "claude"]) -> TerminalInfo {
        // Created by this Mac: the fake channel's hello names its key `abc`.
        TerminalInfo(id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller,
                     observerCount: observers, creator: .device(name: "Batty", keyHash: "abc"), labels: labels,
                     controllerPolicy: creatorOnly ? .creatorOnly : .any)
    }

    static func control(_ agent: RemoteAgentLabels? = labels, controllerName: String? = nil, heldByThisMac: Bool = false) -> RemoteControlInfo {
        RemoteControlInfo(controllerName: controllerName, heldByThisMac: heldByThisMac, creatorIsMine: true, creatorOnlyByOther: false, agent: agent)
    }
}
