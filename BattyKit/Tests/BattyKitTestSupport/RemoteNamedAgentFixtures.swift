// RemoteNamedAgentFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation

enum RemoteNamedAgentFixtures {
    static let me = RemoteRegistryFixture.me

    /// As a coordinator makes it, with an agent terminal's and a Project's labels copied.
    static func agent(_ id: String = "a1", name: String? = "AWS", mine: Bool = true, state: TerminalState = .running, parent: String? = "t1",
                      created: TimeInterval = -3600, lastOutput: TimeInterval? = -720, attention: TerminalAttention = .none,
                      controller: String? = nil, ended: TimeInterval? = nil) -> TerminalInfo {
        var info = RemoteTerminalListModelFixtures.terminal(
            id, creator: mine ? .device(name: "Batty", keyHash: RemoteNamedAgentFixtures.me) : .device(name: "Joe", keyHash: "dd44"), client: "dumont", state: state,
            created: created, lastOutput: lastOutput, controller: controller,
            labels: [RemoteAgentLabels.agentKey: "Alex", RemoteAgentLabels.nameKey: "deploy", RemoteAgentLabels.reasonKey: "because",
                     ProjectSlotRequest.projectLabel: UUID().uuidString, ProjectSlotRequest.slotLabel: "0.0"])
        info.labels[RemoteNamedAgent.label] = name
        info.workingDirectory = "/Developer/AWS"
        info.description = "claude: AWS"
        info.purpose = .agent
        info.parent = parent
        info.attention = attention
        info.endedAt = ended.map { RemoteTerminalListModelFixtures.now.addingTimeInterval($0) }
        return info
    }
}
