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
        for token in ["symbol-name", "color-hex", "from-session", "background_list"] {
            #expect(text.contains(token), "\(token)")
        }
        let full = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        let without = CapabilitiesPayload(
            cliVersion: full.cliVersion, verbs: full.verbs.filter { $0.name != "project create" },
            exitCodes: full.exitCodes, jsonSchemaDialect: full.jsonSchemaDialect)
        let catalogWithout = MCPToolCatalog(payload: without)
        #expect(!catalogWithout.tools.contains { $0.name == "project_create" })
        let reduced = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalogWithout, cliName: "batty")
        #expect(!reduced.contains("from-session"))
        #expect(!reduced.contains("symbol-name"))
    }

    @Test func instructionsStayUnder1800Characters() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty-beta")
        #expect(text.count < 1800, "\(text.count) characters")
    }

    private func catalog(paneSplitWithout argument: String) -> MCPToolCatalog {
        let full = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        let verbs = full.verbs.map { verb -> CapabilitiesVerbPayload in
            guard verb.name == "pane split" else { return verb }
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
    }

    @Test func paneWaitHintAppearsWhenTheToolIsListed() {
        let text = MCPInstructions.text(environment: MCPServerTests.inBatty, catalog: catalog(), cliName: "batty")
        let line = text.components(separatedBy: "\n").first { $0.contains("`pane_wait`") } ?? ""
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
