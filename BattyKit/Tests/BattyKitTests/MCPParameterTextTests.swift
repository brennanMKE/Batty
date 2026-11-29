// MCPParameterTextTests.swift

import BattyXPCCore
import Testing
@testable import batty

struct MCPParameterTextTests {
    private func rewrite(_ text: String, _ spellings: [String: String]) -> String {
        MCPParameterText.rewrite(text, spellings: spellings)
    }

    @Test func longFlagBecomesBacktickedKey() {
        #expect(rewrite("or --timeout passes", ["--timeout": "`timeout`"]) == "or `timeout` passes")
    }

    @Test func shortLongPairCollapsesToOneKey() {
        #expect(rewrite("Needs -c/--command.", ["-c": "`command`", "--command": "`command`"]) == "Needs `command`.")
    }

    @Test func pairOfDifferentKeysKeepsTheSlash() {
        let map = ["--dark-theme": "`dark-theme`", "--light-theme": "`light-theme`"]
        #expect(rewrite("--dark-theme/--light-theme", map) == "`dark-theme`/`light-theme`")
    }

    @Test func loneShortFlagIsNeverRewritten() {
        #expect(rewrite("($SHELL -l -i -c) so", ["-c": "`command`", "--command": "`command`"]) == "($SHELL -l -i -c) so")
    }

    @Test func unknownFlagIsLeftAlone() {
        #expect(rewrite("(-c or --wait)", [:]) == "(-c or --wait)")
        #expect(rewrite("(-c or --wait)", ["--timeout": "`timeout`"]) == "(-c or --wait)")
    }

    @Test func codeSpansAreLeftAlone() {
        let map = ["--self": "`self`", "--json": "`json`"]
        #expect(rewrite("from `list --json` or --self", map) == "from `list --json` or `self`")
    }

    @Test func longestTokenWins() {
        let map = ["--theme": "`theme`", "--theme-dark": "`theme-dark`"]
        #expect(rewrite("--theme, --theme-dark", map) == "`theme`, `theme-dark`")
    }

    @Test func placeholderAfterRewrittenOptionIsDropped() {
        let map = ["--session": "`session`", "--self": "`self`", "--view": "`view`"]
        #expect(rewrite("pass --session <id> or --self", map) == "pass `session` or `self`")
        #expect(rewrite("--view git-status", map) == "`view` git-status")
    }

    @Test func hiddenAndDeprecatedKeysHaveNoSpelling() throws {
        let verbs = CapabilitiesCommand.verbs(flags: MCPToolCatalogTests.flagOn)
        func spellings(_ path: String) throws -> [String: String] {
            let verb = try #require(verbs.first { $0.name == path })
            return MCPParameterText.spellings(for: verb, hidden: MCPToolCatalog.hiddenKeys(verb))
        }
        #expect(try spellings("session close")["--json"] == nil)
        #expect(try spellings("server stop")["--pane"] == nil)
        let split = try spellings("pane split")
        #expect(split["-c"] == "`command`")
        #expect(split["--command"] == "`command`")
        #expect(split["--vertical"] == "`direction` \"vertical\"")
    }
}
