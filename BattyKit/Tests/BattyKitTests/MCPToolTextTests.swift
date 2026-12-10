// MCPToolTextTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct MCPToolTextTests {
    private let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true)))

    private func listedProperties(_ tool: MCPTool) -> [String: MCPJSONValue] {
        if case let .object(fields)? = tool.inputSchema["properties"] { return fields }
        return [:]
    }

    @Test func everyOverrideNamesAToolAndAVisibleParameter() throws {
        for (name, overrides) in MCPToolText.parameterDescriptions {
            let tool = try #require(catalog.tool(named: name), "\(name)")
            let hidden = MCPToolCatalog.hiddenKeys(tool.verb)
            for key in overrides.keys {
                #expect(tool.verb.inputSchema.properties[key] != nil && !hidden.contains(key), "\(name).\(key)")
            }
        }
    }

    @Test func overridesAreShorterThanTheCLIText() throws {
        for (name, overrides) in MCPToolText.parameterDescriptions {
            let tool = try #require(catalog.tool(named: name))
            for (key, text) in overrides where !text.isEmpty {
                let cliText = try #require(tool.verb.inputSchema.properties[key]?.description)
                #expect(text.count < cliText.count, "\(name).\(key)")
            }
        }
    }

    @Test func capabilitiesKeepTheCLIText() throws {
        func verbText(_ tool: String, _ key: String) throws -> String {
            try #require(catalog.tool(named: tool)?.verb.inputSchema.properties[key]?.description)
        }
        #expect(try verbText("pane_split", "wait") == CommandWaitCLI.waitDescription)
        #expect(try verbText("tab_new", "timeout") == CommandWaitCLI.timeoutDescription)
        #expect(try verbText("pane_wait", "timeout") == PaneWaitCommand.timeoutDescription)
        #expect(try verbText("pane_split", "notify") == CommandNotifyCLI.notifyDescription)
    }

    @Test func noMCPParameterDescriptionMentionsAFallback() {
        for tool in catalog.tools {
            for (key, schema) in listedProperties(tool) {
                if case let .string(text)? = schema["description"] {
                    #expect(!text.contains("Falls back to BATTY_"), "\(tool.name).\(key)")
                }
            }
        }
    }

    @Test func projectEditRemoteDescriptionsAreShort() throws {
        let edit = try #require(MCPToolText.parameterDescriptions["project_edit"])
        for key in ["remote", "remote-root", "opens-on", "no-remote"] {
            let text = try #require(edit[key], "\(key)")
            #expect(text.count <= 40, "\(key)")
        }
    }

    @Test func paneSplitToolHasNoServerArgumentWithFlagsOff() throws {
        let off = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: FeatureFlags(sharedProjectImages: true)))
        #expect(listedProperties(try #require(off.tool(named: "pane_split")))["server"] == nil)
        #expect(listedProperties(try #require(catalog.tool(named: "pane_split")))["server"] != nil)
    }

    @Test func emptyOverridesOmitTheDescriptionKey() throws {
        let notify = try #require(catalog.tool(named: "notify"))
        let title = try #require(listedProperties(notify)["title"])
        #expect(title["description"] == nil)
    }
}
