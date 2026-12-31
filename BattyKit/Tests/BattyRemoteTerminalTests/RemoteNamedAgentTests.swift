// RemoteNamedAgentTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// Which terminals are agents that a program in one of this Mac's remote
/// terminals started (#1311).
@MainActor
struct RemoteNamedAgentTests {
    private func name(_ info: TerminalInfo, key: String? = RemoteNamedAgentFixtures.me) -> String? {
        RemoteNamedAgent.name(of: info, myKeyHash: key)
    }

    @Test func aLabelledTerminalStartedFromMineIsAnAgent() {
        #expect(name(RemoteNamedAgentFixtures.agent()) == "AWS")
    }

    @Test func withoutTheLabelItIsNot() {
        #expect(name(RemoteNamedAgentFixtures.agent(name: nil)) == nil)
    }

    @Test func anInteractiveOneIsNot() {
        var info = RemoteNamedAgentFixtures.agent()
        info.purpose = .interactive
        #expect(name(info) == nil)
    }

    @Test func anotherKeysTerminalIsNot() {
        #expect(name(RemoteNamedAgentFixtures.agent(mine: false)) == nil)
    }

    @Test func aLocalCreatorIsNot() {
        var info = RemoteNamedAgentFixtures.agent()
        info.creator = .local(client: "dumont")
        #expect(name(info) == nil)
        info.creator = nil
        #expect(name(info) == nil)
    }

    @Test func withoutAParentItIsNot() {
        #expect(name(RemoteNamedAgentFixtures.agent(parent: nil)) == nil)
    }

    @Test func beforeTheKeyIsKnownNothingIs() {
        #expect(name(RemoteNamedAgentFixtures.agent(), key: nil) == nil)
    }

    @Test func hostileNamesAreCleanedAndCut() {
        #expect(name(RemoteNamedAgentFixtures.agent(name: "  \u{202E}A\u{07}W\u{1B}S\n ")) == "AWS")
        #expect(name(RemoteNamedAgentFixtures.agent(name: String(repeating: "a", count: 200))) == String(repeating: "a", count: 64))
    }

    /// Only looks like another name, or like something that Batty says.
    @Test func aNameCantPoseAsAFactOrHideInAnotherName() {
        #expect(name(RemoteNamedAgentFixtures.agent(name: "AWS\u{200B}\u{200E}\u{2060}")) == "AWS")
        #expect(name(RemoteNamedAgentFixtures.agent(name: "AWS \u{B7} You control")) == "AWS - You control")
        for dot in ["\u{387}", "\u{2022}", "\u{2027}", "\u{2219}", "\u{22C5}"] {
            #expect(name(RemoteNamedAgentFixtures.agent(name: "A \(dot) B")) == "A - B")
        }
        #expect(name(RemoteNamedAgentFixtures.agent(name: "AWS\u{2028}You control")) == "AWS You control")
        #expect(name(RemoteNamedAgentFixtures.agent(name: "\u{1F469}\u{200D}\u{1F4BB} Köln 東京")) == "\u{1F469}\u{200D}\u{1F4BB} Köln 東京")
    }

    @Test(arguments: ["", "  \t", "\u{202E}\u{07}", "\u{200D}\u{2060}\u{FE0F}"])
    func aNameOfControlsOnlyIsNone(label: String) {
        #expect(name(RemoteNamedAgentFixtures.agent(name: label)) == nil)
    }

    /// Its parent is the agent's terminal, not one of this app's.
    @Test func anAgentsAgentCounts() {
        #expect(name(RemoteNamedAgentFixtures.agent("a2", name: "Lint", parent: "a1")) == "Lint")
    }
}
