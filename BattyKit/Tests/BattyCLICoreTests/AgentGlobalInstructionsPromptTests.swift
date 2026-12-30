// AgentGlobalInstructionsPromptTests.swift

import BattyCLICore
import Foundation
import Testing

nonisolated struct AgentGlobalInstructionsPromptTests {
    private static let paths = ["~/.claude/CLAUDE.md", "~/.codex/AGENTS.md", "~/.config/opencode/AGENTS.md"]

    @Test func promptNamesEveryGlobalInstructionsFile() {
        for path in Self.paths {
            #expect(AgentGlobalInstructionsPrompt.text.contains(path))
        }
        #expect(AgentGlobalInstructionsPrompt.text.contains("User Rules"))
        #expect(AgentGlobalInstructionsPrompt.destinations.map(\.path) == Self.paths)
    }

    @Test func noteStartsWithTheHeadingAndTheEnvCheck() {
        let note = AgentGlobalInstructionsPrompt.note
        #expect(note.hasPrefix("## Batty\n\nAt the start of a session, run `env | grep -E '^(BATTY_|BELFRY_HOST=|BELFRY_TERMINAL_ID=)'`."))
        for key in ["BATTY_SESSION_ID", "BATTY_TAB_ID", "BATTY_PANE_ID"] {
            #expect(note.contains(key))
        }
    }

    @Test func noteEndsWithTheIgnoreLine() {
        #expect(AgentGlobalInstructionsPrompt.note.hasSuffix("If neither `BATTY_PANE_ID` nor `BELFRY_TERMINAL_ID` is set, you are not in Batty; ignore this section."))
    }

    @Test func envCheckPatternMatchesIdentityButNoSecrets() throws {
        let regex = try NSRegularExpression(pattern: AgentGlobalInstructionsPrompt.envCheckPattern)
        let lines = ["BATTY_PANE_ID=x", "BATTY_BUNDLE_ID=x", "BELFRY_HOST=cameron", "BELFRY_TERMINAL_ID=t1", "BELFRY_STATUS_SECRET=s", "BELFRY_CONTROL_SECRET=s", "BELFRY_SOCKET=/tmp/x", "TERM_PROGRAM=Belfry"]
        let matched = lines.filter { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        #expect(matched == Array(lines.prefix(4)))
    }

    @Test func noteTellsARemoteTerminalAgentNotToDriveThatMacsBatty() throws {
        let note = AgentGlobalInstructionsPrompt.note
        let lines = note.components(separatedBy: "\n")
        let guidance = try #require(lines.firstIndex(of: AgentContextNote.remoteTerminalGuidance))
        let lastRule = try #require(lines.lastIndex { AgentContextNote.ruleLines(cliName: "batty").contains($0) })
        let ignore = try #require(lines.firstIndex(of: AgentGlobalInstructionsPrompt.ignoreLine))
        #expect(lastRule < guidance)
        #expect(guidance < ignore)
        #expect(note.contains("BELFRY_TERMINAL_ID"))
        #expect(note.contains("belfry context"))
    }

    @Test func noteCarriesEverySharedRuleLine() {
        let lines = AgentGlobalInstructionsPrompt.note.components(separatedBy: "\n")
        for rule in AgentContextNote.ruleLines(cliName: "batty") {
            #expect(lines.contains(rule))
        }
    }

    @Test func noteNamesBothCLIs() {
        let note = AgentGlobalInstructionsPrompt.note
        #expect(note.contains("`batty-beta`"))
        #expect(note.contains("`batty mcp`"))
        #expect(!note.contains("batty-beta capabilities"))
    }

    @Test func noteHasExactlyOneHeading() {
        let note = AgentGlobalInstructionsPrompt.note
        let headings = note.components(separatedBy: "\n").filter { $0.hasPrefix("#") }
        #expect(headings == ["## Batty"])
        #expect(!note.contains("```"))
    }

    @Test func promptEmbedsTheNoteInAFence() {
        let text = AgentGlobalInstructionsPrompt.text
        #expect(text.contains("```markdown\n" + AgentGlobalInstructionsPrompt.note + "\n```"))
        #expect(text.contains("replace that whole section"))
        #expect(text.contains("do not add a second one"))
    }

    @Test(arguments: [".claude/skills/batty-cli/SKILL.md", "docs/batty-cli-agent-workflows.md", "website/docs/index.md", "website/llms-full.txt"])
    func documentsCarryThePrompt(relativePath: String) throws {
        // #filePath: .../BattyKit/Tests/BattyCLICoreTests/AgentGlobalInstructionsPromptTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: relativePath, directoryHint: .notDirectory)
        let contents = try String(contentsOf: url, encoding: .utf8)
        #expect(contents.contains(AgentGlobalInstructionsPrompt.text))
    }

    @Test func noteExplainsTheBundleIDMarker() {
        let note = AgentGlobalInstructionsPrompt.note
        for needle in ["BATTY_BUNDLE_ID", "co.sstools.Batty.beta", "batty-beta"] {
            #expect(note.contains(needle))
        }
    }
}
