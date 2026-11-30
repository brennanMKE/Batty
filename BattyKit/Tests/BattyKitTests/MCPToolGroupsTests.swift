// MCPToolGroupsTests.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct MCPToolGroupsTests {
    @Test func claudeCodeClientLoadsEveryGroup() {
        #expect(MCPToolGroup.clientGroups(clientName: "claude-code") == Set(MCPToolGroup.allCases))
    }

    @Test(arguments: [nil, "t", "", "Claude-Code", "claude-code-beta", "claude-ai", "codex-mcp-client"] as [String?])
    func otherClientNamesLoadNoGroup(name: String?) {
        #expect(MCPToolGroup.clientGroups(clientName: name).isEmpty)
    }

    private func catalog(_ flags: FeatureFlags = MCPToolCatalogTests.flagOn) -> MCPToolCatalog {
        MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: flags))
    }

    @Test(arguments: [MCPToolCatalogTests.flagOn, MCPToolCatalogTests.flagOff])
    func everyCatalogToolIsCoreOrInExactlyOneGroup(flags: FeatureFlags) {
        let catalog = catalog(flags)
        for tool in catalog.tools {
            let groups = MCPToolGroup.allCases.filter { MCPToolGroup.membership[$0]?.contains(tool.name) == true }
            #expect(groups.count <= 1, "\(tool.name) is in \(groups)")
        }
        let names = Set(self.catalog().tools.map(\.name))
        for (group, members) in MCPToolGroup.membership {
            for name in members {
                #expect(names.contains(name), "\(group): \(name) is not a catalog tool")
            }
        }
    }

    /// A new verb lands in core unless placed in a group, so this pins the
    /// core list: adding one is a deliberate choice.
    @Test func coreToolsAreTheChosenSet() {
        let core = catalog().tools.map(\.name).filter { MCPToolGroup.group(ofTool: $0) == nil }
        #expect(Set(core) == [
            "capabilities", "list", "new", "id", "ping", "status", "session_info", "session_rename",
            "session_set", "session_focus", "session_close", "tab_new", "tab_rename", "tab_focus",
            "tab_close", "pane_split", "pane_wait", "pane_state", "pane_focus", "pane_hide",
            "pane_show", "pane_close", "pane_output", "notify", "bell_list",
        ])
    }

    @Test(arguments: [MCPToolCatalogTests.flagOn, MCPToolCatalogTests.flagOff])
    func coreListStaysWithinByteBudget(flags: FeatureFlags) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = MCPToolListing(catalog: catalog(flags), loaded: []).listEntries
        let bytes = try encoder.encode(MCPJSONValue.array(entries)).count
        print("MCP core tools/list tools array: \(bytes) bytes")
        #expect(bytes <= 16_100, "\(bytes) bytes")
    }

    @Test func allGroupsListingIsTheFullCatalogWithoutBattyTools() {
        let catalog = catalog()
        let listing = MCPToolListing(catalog: catalog, loaded: Set(MCPToolGroup.allCases))
        #expect(listing.listEntries == catalog.tools.map(\.listEntry))
    }

    @Test func battyToolsEntryEnumeratesTheGroups() {
        let entry = MCPToolGroup.metaToolEntry()
        #expect(entry["name"] == .string("batty_tools"))
        #expect(entry["inputSchema"]?["properties"]?["enable"]?["items"]?["enum"] == .array(MCPToolGroup.allCases.map { .string($0.rawValue) }))
        #expect(entry["annotations"]?["readOnlyHint"] == nil)
        #expect(entry["annotations"]?["destructiveHint"] == nil)
    }

    @Test func startupGroupsAreEmptyByDefault() {
        let store = TestDefaults()
        defer { store.tearDown() }
        #expect(MCPToolGroup.startupGroups(allToolsFlag: false, defaults: store.defaults).isEmpty)
    }

    @Test func allToolsFlagLoadsEveryGroup() {
        let store = TestDefaults()
        defer { store.tearDown() }
        #expect(MCPToolGroup.startupGroups(allToolsFlag: true, defaults: store.defaults) == Set(MCPToolGroup.allCases))
    }

    @Test func preferenceLoadsEveryGroup() {
        let store = TestDefaults()
        defer { store.tearDown() }
        store.defaults.set(true, forKey: MCPToolGroupsPreference.loadAllKey)
        #expect(MCPToolGroup.startupGroups(allToolsFlag: false, defaults: store.defaults) == Set(MCPToolGroup.allCases))
    }

    @Test func nilDefaultsLoadsNoGroup() {
        #expect(MCPToolGroup.startupGroups(allToolsFlag: false, defaults: nil).isEmpty)
    }
}
