// AgentSkillRecipeTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// Every `batty` invocation in the skill's code blocks names a verb the
/// flag-on CLI ships, so a renamed or removed verb can't linger in a recipe.
/// Flags are checked by `AgentSkillFlagDriftTests`.
struct AgentSkillRecipeTests {
    private static func skillMarkdown() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: ".claude/skills/batty-cli/SKILL.md", directoryHint: .notDirectory)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func codeLines(_ markdown: String) -> [String] {
        var inFence = false
        var lines: [String] = []
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                inFence.toggle()
            } else if inFence {
                lines.append(line)
            }
        }
        return lines
    }

    @Test func everyBattyInvocationUsesAShippedVerbAndFlag() throws {
        let payload = CapabilitiesCommand.buildPayload(flags: .allOnForTests)
        let verbs = Dictionary(uniqueKeysWithValues: payload.verbs.map { ($0.name, $0) })
        let nouns = Set(payload.verbs.compactMap { $0.name.split(separator: " ").count == 2 ? String($0.name.split(separator: " ")[0]) : nil })
        var checked = 0
        for line in Self.codeLines(try Self.skillMarkdown()) {
            for marker in ["\"$BATTY\" ", "batty-beta ", "batty "] {
                guard let range = line.range(of: marker) else { continue }
                let rest = String(line[range.upperBound...]).replacing(/"[^"]*"/, with: "\"\"")
                let words = rest.split(separator: " ").map(String.init)
                guard let first = words.first, first.first?.isLetter == true else { break }
                let path = nouns.contains(first) && words.count > 1 ? "\(first) \(words[1])" : first
                let verb = try #require(verbs[path], "SKILL.md runs `\(path)`, which the CLI does not ship: \(line)")
                let known = Set(verb.inputSchema.properties.values.flatMap { $0.names + ($0.enumValueNames?.values.flatMap { $0 } ?? []) })
                // Words after a bare `--` are the command `server start` runs, not flags.
                for word in words.prefix(while: { $0 != "--" }) where word.hasPrefix("--") {
                    let flag = String(word.split(separator: "=")[0]).trimmingCharacters(in: CharacterSet(charactersIn: ")`;"))
                    #expect(known.contains(flag), "SKILL.md passes \(flag) to `\(path)`: \(line)")
                }
                checked += 1
                break
            }
        }
        #expect(checked >= 10)
    }

    @Test func skillStatesOneMinimumBattyVersionUpFront() throws {
        let markdown = try Self.skillMarkdown()
        let head = markdown.components(separatedBy: "\n").prefix(10)
        #expect(head.contains { $0.contains("Requires Batty `1.5.0` or later") })
        #expect(!markdown.contains("Authored against"))
        #expect(!markdown.contains("Minimum compatible"))
    }

    @Test func skillStaysThin() throws {
        let markdown = try Self.skillMarkdown()
        #expect(markdown.components(separatedBy: "\n").count <= 166)
        #expect(markdown.contains("capabilities --json"))
        #expect(markdown.contains("agent context"))
    }

    @Test func skillHasNoGitCloneOrInstallScript() throws {
        let markdown = try Self.skillMarkdown()
        #expect(!markdown.contains("git clone"))
        #expect(!markdown.contains("install.sh"))
        #expect(!markdown.contains("Beta only"))
    }

    @Test func skillNamesTheSiteDownloadAfterAgentInstall() throws {
        let markdown = try Self.skillMarkdown()
        let install = try #require(markdown.range(of: "agent install"))
        let url = try #require(markdown.range(of: CapabilitiesCommand.skillDownloadURL))
        #expect(install.lowerBound < url.lowerBound)
    }

    @Test func skillCarriesTheWebdriverRule() throws {
        let markdown = try Self.skillMarkdown()
        #expect(markdown.contains("webdriver"))
        #expect(markdown.contains("safaridriver"))
    }

    @Test func skillDescriptionNamesInteractiveInput() throws {
        let markdown = try Self.skillMarkdown()
        let description = markdown.components(separatedBy: "\n").first { $0.hasPrefix("description:") }
        #expect(description?.contains("user's input") == true)
        #expect(description?.contains("y/N") == true)
    }

    @Test func skillSaysNeverAnswerAConfirmation() throws {
        let markdown = try Self.skillMarkdown()
        #expect(markdown.contains("Never pipe or type an answer"))
        #expect(markdown.components(separatedBy: "\n").contains {
            $0.contains("pane split --vertical --command") && !$0.contains("--wait")
        })
        #expect(markdown.components(separatedBy: "\n").contains { $0.contains("pane wait --pane") })
    }
}
