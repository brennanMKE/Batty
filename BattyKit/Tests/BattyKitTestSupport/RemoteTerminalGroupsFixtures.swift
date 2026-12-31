// RemoteTerminalGroupsFixtures.swift

@testable import BattyKit
import BelfryProtocol
import Foundation

enum RemoteTerminalStartedFromMineGroupFixtures {
    static func child(_ id: String = "t2", asks: Bool = true, mine: Bool = true, state: TerminalState = .running, kind: TerminalKind = .terminal,
                      parent: String? = "t1", client: String? = "belfry") -> TerminalInfo {
        var info = RemoteRegistryFixture.terminal(
            id, mine: mine, client: client, state: state,
            labels: [ProjectSlotRequest.projectLabel: "p1", ProjectSlotRequest.slotLabel: "0.0"], parent: parent)
        info.attention = TerminalAttention(level: asks ? .question : .none)
        info.kind = kind
        return info
    }
}
