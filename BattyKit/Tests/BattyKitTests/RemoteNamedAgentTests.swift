// RemoteNamedAgentTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

/// Which terminals are agents that a program in one of this Mac's remote
/// terminals started (#1311).
@MainActor
struct RemoteNamedAgentTests {
    static let me = RemoteRegistryFixture.me

    /// As a coordinator makes it, with an agent terminal's and a Project's labels copied.
    static func agent(_ id: String = "a1", name: String? = "AWS", mine: Bool = true, state: TerminalState = .running, parent: String? = "t1",
                      created: TimeInterval = -3600, lastOutput: TimeInterval? = -720, attention: TerminalAttention = .none,
                      controller: String? = nil, ended: TimeInterval? = nil) -> TerminalInfo {
        var info = RemoteTerminalListModelTests.terminal(
            id, creator: mine ? .device(name: "Batty", keyHash: me) : .device(name: "Joe", keyHash: "dd44"), client: "dumont", state: state,
            created: created, lastOutput: lastOutput, controller: controller,
            labels: [RemoteAgentLabels.agentKey: "Alex", RemoteAgentLabels.nameKey: "deploy", RemoteAgentLabels.reasonKey: "because",
                     ProjectSlotRequest.projectLabel: UUID().uuidString, ProjectSlotRequest.slotLabel: "0.0"])
        info.labels[RemoteNamedAgent.label] = name
        info.workingDirectory = "/Developer/AWS"
        info.description = "claude: AWS"
        info.purpose = .agent
        info.parent = parent
        info.attention = attention
        info.endedAt = ended.map { RemoteTerminalListModelTests.now.addingTimeInterval($0) }
        return info
    }

    private func name(_ info: TerminalInfo, key: String? = me) -> String? {
        RemoteNamedAgent.name(of: info, myKeyHash: key)
    }

    @Test func aLabelledTerminalStartedFromMineIsAnAgent() {
        #expect(name(Self.agent()) == "AWS")
    }

    @Test func withoutTheLabelItIsNot() {
        #expect(name(Self.agent(name: nil)) == nil)
    }

    @Test func anInteractiveOneIsNot() {
        var info = Self.agent()
        info.purpose = .interactive
        #expect(name(info) == nil)
    }

    @Test func anotherKeysTerminalIsNot() {
        #expect(name(Self.agent(mine: false)) == nil)
    }

    @Test func aLocalCreatorIsNot() {
        var info = Self.agent()
        info.creator = .local(client: "dumont")
        #expect(name(info) == nil)
        info.creator = nil
        #expect(name(info) == nil)
    }

    @Test func withoutAParentItIsNot() {
        #expect(name(Self.agent(parent: nil)) == nil)
    }

    @Test func beforeTheKeyIsKnownNothingIs() {
        #expect(name(Self.agent(), key: nil) == nil)
    }

    @Test func hostileNamesAreCleanedAndCut() {
        #expect(name(Self.agent(name: "  \u{202E}A\u{07}W\u{1B}S\n ")) == "AWS")
        #expect(name(Self.agent(name: String(repeating: "a", count: 200))) == String(repeating: "a", count: 64))
    }

    /// Only looks like another name, or like something that Batty says.
    @Test func aNameCantPoseAsAFactOrHideInAnotherName() {
        #expect(name(Self.agent(name: "AWS\u{200B}\u{200E}\u{2060}")) == "AWS")
        #expect(name(Self.agent(name: "AWS \u{B7} You control")) == "AWS - You control")
        for dot in ["\u{387}", "\u{2022}", "\u{2027}", "\u{2219}", "\u{22C5}"] {
            #expect(name(Self.agent(name: "A \(dot) B")) == "A - B")
        }
        #expect(name(Self.agent(name: "AWS\u{2028}You control")) == "AWS You control")
        #expect(name(Self.agent(name: "\u{1F469}\u{200D}\u{1F4BB} Köln 東京")) == "\u{1F469}\u{200D}\u{1F4BB} Köln 東京")
    }

    @Test(arguments: ["", "  \t", "\u{202E}\u{07}", "\u{200D}\u{2060}\u{FE0F}"])
    func aNameOfControlsOnlyIsNone(label: String) {
        #expect(name(Self.agent(name: label)) == nil)
    }

    /// Its parent is the agent's terminal, not one of this app's.
    @Test func anAgentsAgentCounts() {
        #expect(name(Self.agent("a2", name: "Lint", parent: "a1")) == "Lint")
    }
}
