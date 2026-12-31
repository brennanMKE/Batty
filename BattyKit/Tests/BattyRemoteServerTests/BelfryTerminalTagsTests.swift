// BelfryTerminalTagsTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import Testing

nonisolated struct BelfryTerminalTagsTests {
    @Test func clientNamesAreBattyAndBattyBeta() {
        #expect(BelfryTerminalTags.clientName(for: .prod) == "batty")
        #expect(BelfryTerminalTags.clientName(for: .beta) == "batty-beta")
        for variant in ServiceNames.Variant.allCases {
            #expect(TerminalCreator.isValidLocalClient(BelfryTerminalTags.clientName(for: variant)))
        }
    }

    @Test func agentTagsAreAgentAndAgentName() {
        #expect(BelfryTerminalTags.agent("claude") == ["agent", "agent.claude"])
        #expect(BelfryTerminalTags.agent("agent") == ["agent"])
    }

    @Test func agentTagForAnUnusableValueIsDropped() {
        #expect(BelfryTerminalTags.agent("Bad Name!") == ["agent"])
    }

    @Test func projectSlugCollapsesTrimsAndLowercases() {
        #expect(BelfryTerminalTags.projectSlug("My  Project!") == "my-project")
        #expect(BelfryTerminalTags.projectSlug("--Batty_2.0--") == "batty-2-0")
        #expect(BelfryTerminalTags.projectSlug("Café Ops") == "caf-ops")
        #expect(BelfryTerminalTags.project(named: "My  Project!") == ["project.my-project"])
    }

    @Test func slugDropsInvalidAndLongNames() throws {
        let long = try #require(BelfryTerminalTags.projectSlug(String(repeating: "a", count: 100)))
        #expect(long.utf8.count == 56)
        let cutAtDash = try #require(BelfryTerminalTags.projectSlug(String(repeating: "a", count: 55) + " b" + String(repeating: "c", count: 20)))
        #expect(cutAtDash == String(repeating: "a", count: 55))
        #expect(!cutAtDash.hasSuffix("-"))
        for name in ["!!!", "", "日本語"] {
            #expect(BelfryTerminalTags.projectSlug(name) == nil)
            #expect(BelfryTerminalTags.project(named: name).isEmpty)
        }
    }

    @Test func defaultTagsMatchBelfryRules() throws {
        let rule = try Regex("^[a-z0-9._-]{1,64}$")
        let agents = ["claude", "agent", "codex", "a.b_c-d", String(repeating: "z", count: 32), "Bad Name!"]
        let names = ["Batty", "My  Project!", "--Batty_2.0--", "Café Ops", String(repeating: "Long name ", count: 20), "日本語", "x"]
        let tags = agents.flatMap(BelfryTerminalTags.agent) + names.flatMap(BelfryTerminalTags.project(named:))
        #expect(!tags.isEmpty)
        for tag in tags {
            #expect(tag.wholeMatch(of: rule) != nil, "\(tag)")
            #expect(tag.utf8.count <= 64)
        }
        #expect(TerminalTags.problem(with: tags) == nil)
    }

    @Test func sanitizedCapsAtThirtyTwoAndDropsInvalid() {
        let valid = (0..<40).map { String(format: "tag%02d", $0) }
        let tooLong = String(repeating: "x", count: 65)
        let sanitized = BelfryTerminalTags.sanitized(valid + ["UPPER", tooLong, "tag00"])
        #expect(sanitized.count == 32)
        #expect(sanitized == Array(valid.prefix(32)))
        #expect(!sanitized.contains("UPPER") && !sanitized.contains(tooLong))
    }

    @Test func problemCountsAgentTagsTowardThe32Limit() {
        let thirty = (0..<30).map { "t\($0)" }
        let own = BelfryTerminalTags.agent("codex")
        #expect(BelfryTerminalTags.problem(userTags: thirty, adding: own) == nil)
        #expect(BelfryTerminalTags.problem(userTags: thirty + ["t30"], adding: own) != nil)
        #expect(BelfryTerminalTags.problem(userTags: ["agent"], adding: own) == nil)
        #expect(BelfryTerminalTags.problem(userTags: ["Bad Tag"], adding: []) != nil)
        #expect(BelfryTerminalTags.withUserTags(own, ["build", "agent"]) == ["agent", "agent.codex", "build"])
    }
}
