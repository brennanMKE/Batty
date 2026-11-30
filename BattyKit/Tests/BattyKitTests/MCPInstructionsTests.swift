// MCPInstructionsTests.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct MCPInstructionsTests {
    private func catalog(_ flags: FeatureFlags = MCPToolCatalogTests.flagOn) -> MCPToolCatalog {
        MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: flags))
    }

    @Test func everyHintResolvesInTheFlagOnCatalog() {
        #expect(MCPInstructions.applicableHints(catalog: catalog()) == MCPInstructions.hints)
    }

    @Test func everyBacktickedNameIsACatalogToolOrProperty() {
        let catalog = catalog()
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog, cliName: "batty")
        let known = Set(catalog.tools.map(\.name)).union(catalog.tools.flatMap { $0.verb.inputSchema.properties.keys })
        let parts = text.components(separatedBy: "`")
        let tokens = stride(from: 1, to: parts.count, by: 2).map { parts[$0] }
        let names = tokens.filter { $0 != "batty" && $0.range(of: "^[a-z][a-z_]*$", options: .regularExpression) != nil }
        #expect(!names.isEmpty)
        for name in names {
            #expect(known.contains(name), "unknown name \(name)")
        }
    }

    private static let backtickedReplyFields: Set<String> = ["exitCode"]
    // The `pane_wait` line names the `pane_split` argument it resumes.
    private static let crossReferences: [String: String] = ["wait": "pane_split"]

    /// Each backticked argument in a hint line must be a property of a tool
    /// named earlier in that line, so a line can't hand a tool an argument it rejects.
    @Test func everyBacktickedArgumentBelongsToAToolNamedBeforeIt() {
        let catalog = catalog()
        let toolNames = Set(catalog.tools.map(\.name))
        for hint in MCPInstructions.hints {
            let parts = hint.line.components(separatedBy: "`")
            var seen: [String] = []
            for index in stride(from: 1, to: parts.count, by: 2) {
                let token = parts[index].components(separatedBy: ":")[0]
                guard token.range(of: "^[a-z][a-zA-Z_-]*$", options: .regularExpression) != nil else { continue }
                if toolNames.contains(token) {
                    seen.append(token)
                    continue
                }
                if Self.backtickedReplyFields.contains(token) { continue }
                let owners = (seen + [Self.crossReferences[token]].compactMap { $0 }).filter { catalog.verb(forToolName: $0)?.inputSchema.properties[token] != nil }
                #expect(!owners.isEmpty, "`\(token)` in \"\(hint.line)\" is not an argument of \(seen)")
            }
        }
    }

    @Test func devServerHintNamesServerShare() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        #expect(text.contains("`server_share`"))
        #expect(!text.contains("server_attach"))
    }

    @Test func incompleteEnvironmentNamesTheProblemAndNoPane() {
        let env = [BattyContextEnvironmentKey.paneID.rawValue: MCPServerTests.paneID]
        let text = MCPInstructions.text(environment: env, catalog: catalog(), cliName: "batty")
        #expect(text.contains("incomplete"))
        #expect(text.contains("pass ids"))
        #expect(!text.contains("act on this Pane"))
    }

    @Test func projectCreateHintSuggestsSymbolColorAndBackground() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        for token in ["from-session", "background_list", "a symbol and color"] {
            #expect(text.contains(token), "\(token)")
        }
        #expect(!text.contains("symbol-name"))
        #expect(!text.contains("color-hex"))
        let full = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        let without = CapabilitiesPayload(
            cliVersion: full.cliVersion, verbs: full.verbs.filter { $0.name != "project create" },
            exitCodes: full.exitCodes, jsonSchemaDialect: full.jsonSchemaDialect)
        let catalogWithout = MCPToolCatalog(payload: without)
        #expect(!catalogWithout.tools.contains { $0.name == "project_create" })
        let reduced = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalogWithout, cliName: "batty")
        #expect(!reduced.contains("from-session"))
        #expect(!reduced.contains("a symbol and color"))
    }

    @Test func staticSitesHintDoesNotPushOpen() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        #expect(text.contains("`server_serve`"))
        #expect(text.contains("python3 -m http.server"))
        #expect(!text.contains("open: true"))
    }

    // Margin under Claude Code's 2048-character cap on MCP instructions (#0706).
    @Test func instructionsStayUnder1800Characters() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty-beta")
        #expect(text.count < 1800, "\(text.count) characters")
    }

    private func catalog(paneSplitWithout argument: String) -> MCPToolCatalog {
        catalog(verb: "pane split", without: argument)
    }

    private func catalog(withoutVerb name: String) -> MCPToolCatalog {
        let full = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        return MCPToolCatalog(payload: CapabilitiesPayload(
            cliVersion: full.cliVersion, verbs: full.verbs.filter { $0.name != name },
            exitCodes: full.exitCodes, jsonSchemaDialect: full.jsonSchemaDialect))
    }

    private func line(containing token: String, in text: String) -> String {
        text.components(separatedBy: "\n").first { $0.contains(token) } ?? ""
    }

    private func catalog(verb name: String, without argument: String) -> MCPToolCatalog {
        let full = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        let verbs = full.verbs.map { verb -> CapabilitiesVerbPayload in
            guard verb.name == name else { return verb }
            var properties = verb.inputSchema.properties
            properties[argument] = nil
            return CapabilitiesVerbPayload(
                name: verb.name, abstract: verb.abstract, aliases: verb.aliases,
                inputSchema: CapabilitiesInputSchemaPayload(
                    properties: properties, required: verb.inputSchema.required,
                    conflicts: verb.inputSchema.conflicts),
                annotations: verb.annotations)
        }
        return MCPToolCatalog(payload: CapabilitiesPayload(
            cliVersion: full.cliVersion, verbs: verbs,
            exitCodes: full.exitCodes, jsonSchemaDialect: full.jsonSchemaDialect))
    }

    @Test(arguments: ["command", "wait"])
    func interactiveInputHintDropsWithoutCommandOrWait(argument: String) {
        let reduced = catalog(paneSplitWithout: argument)
        let hints = MCPInstructions.applicableHints(catalog: reduced)
        #expect(!hints.contains { $0.line.contains("user's input") })
        #expect(hints.contains { $0.arguments == ["view"] })
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: reduced, cliName: "batty")
        #expect(!text.contains("never pipe"))
    }

    @Test func waitLineSaysAFailedCommandIsANormalResult() throws {
        let hint = try #require(MCPInstructions.applicableHints(catalog: catalog()).first { $0.arguments == ["command", "wait"] })
        #expect(hint.line.contains("exitCode"))
        #expect(hint.line.contains("not a tool error"))
    }

    @Test func interactiveInputHintTellsTheAgentNeverToAnswer() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        for token in ["`pane_split`", "`wait: true`", "user's input", "never pipe or type an answer"] {
            #expect(text.contains(token), "\(token)")
        }
        let input = line(containing: "user's input", in: text)
        for token in ["Split without `wait`", "which Pane", "`pane_wait`"] {
            #expect(input.contains(token), "\(token)")
        }
    }

    @Test func inputHintDropsWithoutPaneWait() {
        let reduced = catalog(withoutVerb: "pane wait")
        #expect(!MCPInstructions.applicableHints(catalog: reduced).contains { $0.line.contains("user's input") })
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: reduced, cliName: "batty")
        #expect(!text.contains("Split without"))
    }

    @Test func listHintNamesScopeAndSelf() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let listLine = line(containing: "`list`", in: text)
        for token in ["`list`", "`scope`", "self: true"] {
            #expect(listLine.contains(token), "\(token)")
        }
        let reduced = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(verb: "list", without: "self"), cliName: "batty")
        #expect(!reduced.contains("Your Session's Panes"))
    }

    @Test func serverStopHintSaysTheProcessStatusPaneCloses() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let stop = line(containing: "`server_stop`", in: text)
        #expect(stop.contains("Process Status Pane"))
        #expect(stop.contains("`close-terminal`"))
    }

    @Test func otherSessionServerHintNamesListAndWait() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let other = line(containing: "`server_list`", in: text)
        #expect(other.contains("`server_wait`"))
        #expect(other.contains("`server_list` (`name`); `server_wait` by `name` or `port`"))
        #expect(!other.contains("`server_list` by `name` or `port`"))
        let reduced = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(withoutVerb: "server wait"), cliName: "batty")
        #expect(!reduced.contains("server_wait"))
        #expect(!reduced.contains("Another Session's server"))
    }

    @Test func projectHintGivesALowOpacityRange() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let project = line(containing: "`project_create`", in: text)
        #expect(project.contains("`opacity`"))
        #expect(project.contains("10-20"))
    }

    @Test func positionalLineNamesTheCLIName() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty-beta")
        #expect(text.contains("`batty-beta list panes`"))
    }

    @Test func muteIsLeftToTheToolDescription() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        #expect(!text.lowercased().contains("mute"))
    }

    @Test func paneWaitHintAppearsWhenTheToolIsListed() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let line = text.components(separatedBy: "\n").first { $0.hasPrefix("- `pane_wait`") } ?? ""
        #expect(line.contains("`pane_state`"))
        #expect(line.contains("neither sends input"))
    }

    @Test func closeHintNamesTheIdArguments() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let line = text.components(separatedBy: "\n").first { $0.contains("`pane_close`") } ?? ""
        #expect(line.contains("`pane`"))
        #expect(line.contains("`session`"))
    }
}

extension MCPInstructionsTests {
    private static func marked(_ variant: ServiceNames.Variant) -> [String: String] {
        var env = MCPServerTests.inBatty
        env[BattyContextEnvironment.bundleIDKey] = variant.appBundleIdentifier
        return env
    }

    @Test func foreignPaneInstructionsNameTheOtherCLIAndNoPane() {
        let text = MCPInstructions.text(environment: Self.marked(.prod), catalog: catalog(), cliName: "batty-beta", own: .beta)
        #expect(text.contains("`batty`"))
        #expect(text.contains("Batty Beta"))
        for absent in [MCPServerTests.sessionID, MCPServerTests.tabID, MCPServerTests.paneID, "act on this Pane"] {
            #expect(!text.contains(absent))
        }
    }

    @Test func foreignPaneBacktickedNamesAreKnown() {
        let catalog = catalog()
        let text = MCPInstructions.text(environment: Self.marked(.prod), catalog: catalog, cliName: "batty-beta", own: .beta)
        let known = Set(catalog.tools.map(\.name)).union(catalog.tools.flatMap { $0.verb.inputSchema.properties.keys })
        let parts = text.components(separatedBy: "`")
        let tokens = stride(from: 1, to: parts.count, by: 2).map { parts[$0] }
        let names = tokens.filter { !["batty", "batty-beta"].contains($0) && $0.range(of: "^[a-z][a-z_]*$", options: .regularExpression) != nil }
        #expect(!names.isEmpty)
        for name in names {
            #expect(known.contains(name), "unknown name \(name)")
        }
    }

    @Test func ownMarkerKeepsActOnThisPane() {
        let text = MCPInstructions.text(environment: Self.marked(.beta), catalog: catalog(), cliName: "batty-beta", own: .beta)
        #expect(text.contains(MCPServerTests.paneID))
        #expect(text.contains("act on this Pane"))
    }

    @Test func foreignMessageNamesTheOwningAppAndCLI() {
        let message = IDCommand.foreignMessage(bundleID: "co.sstools.Batty", own: .beta)
        #expect(message.contains("Batty (co.sstools.Batty)"))
        #expect(message.contains("`batty id`"))
        #expect(IDCommand.foreignMessage(bundleID: "com.example.Other", own: .beta).contains("another Batty app"))
    }
}
