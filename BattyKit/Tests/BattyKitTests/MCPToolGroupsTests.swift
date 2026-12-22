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

    /// Beta's flags: the remote verbs listed.
    static let remoteOn = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true)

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
        let names = Set(self.catalog(Self.remoteOn).tools.map(\.name))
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
        let offered = MCPToolGroup.offered(in: catalog())
        let entry = MCPToolGroup.metaToolEntry(offered: offered)
        #expect(entry["name"] == .string("batty_tools"))
        #expect(entry["inputSchema"]?["properties"]?["enable"]?["items"]?["enum"] == .array(offered.map { .string($0.rawValue) }))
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

    // MARK: - Remote (#0834)

    @Test func remoteGroupHoldsTheChangingRemoteTools() {
        let catalog = catalog(Self.remoteOn)
        let remote = catalog.tools.map(\.name).filter { $0.hasPrefix("remote_") }
        #expect(remote.filter { MCPToolGroup.group(ofTool: $0) == .remote }.sorted() == ["remote_attach", "remote_open", "remote_set", "remote_terminate"])
    }

    @Test func remoteReadToolsAreCore() {
        let catalog = catalog(Self.remoteOn)
        let core = catalog.tools.map(\.name).filter { $0.hasPrefix("remote_") && MCPToolGroup.group(ofTool: $0) == nil }
        #expect(core.sorted() == ["remote_list", "remote_output", "remote_servers", "remote_usage"])
        let listed = MCPToolListing(catalog: catalog, loaded: []).listedTools.map(\.name)
        #expect(Set(core).isSubset(of: Set(listed)))
        #expect(!listed.contains("remote_open"))
    }

    @Test(arguments: [MCPToolCatalogTests.flagOn, MCPToolCatalogTests.flagOff])
    func remoteGroupNotOfferedWithoutTheFlag(flags: FeatureFlags) {
        let catalog = catalog(flags)
        #expect(!catalog.tools.contains { $0.name.hasPrefix("remote_") })
        let listing = MCPToolListing(catalog: catalog, loaded: [])
        #expect(!listing.unloadedGroups.contains(.remote))
        #expect(!MCPToolGroup.offered(in: catalog).contains(.remote))
        let battyTools = listing.listEntries.last
        guard case let .array(values)? = battyTools?["inputSchema"]?["properties"]?["enable"]?["items"]?["enum"] else {
            Issue.record("no batty_tools enum")
            return
        }
        #expect(!values.contains(.string("remote")))
        // Every offered group loaded counts as all loaded, without `remote`.
        #expect(MCPToolListing(catalog: catalog, loaded: Set(MCPToolGroup.offered(in: catalog))).allLoaded)
    }

    @Test func remoteGroupOfferedWithTheFlag() {
        let catalog = catalog(Self.remoteOn)
        #expect(MCPToolGroup.offered(in: catalog).contains(.remote))
        #expect(MCPToolListing(catalog: catalog, loaded: []).unloadedGroups.contains(.remote))
    }

    @Test func coreListWithRemoteFlagsStaysWithinByteBudget() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = MCPToolListing(catalog: catalog(Self.remoteOn), loaded: []).listEntries
        let bytes = try encoder.encode(MCPJSONValue.array(entries)).count
        print("MCP core tools/list tools array, remote on: \(bytes) bytes")
        #expect(bytes <= 20_500, "\(bytes) bytes")
    }

    // MARK: - In a remote terminal

    private func remoteListing(_ groups: Set<MCPToolGroup> = []) -> MCPToolListing {
        MCPToolListing(catalog: catalog(Self.remoteOn), loaded: groups, remoteTerminal: true)
    }

    private static let serverTools: Set<String> = [
        "server_start", "server_restart", "server_stop", "server_list", "server_wait",
        "server_serve", "server_share", "server_unshare", "server_tailnet",
    ]

    @Test func remoteTerminalListsOnlyWorkingTools() {
        let core: Set<String> = ["capabilities", "ping", "status", "notify"]
        #expect(Set(remoteListing().listedTools.map(\.name)) == core)
        #expect(Set(remoteListing(Set(MCPToolGroup.allCases)).listedTools.map(\.name)) == core.union(Self.serverTools))
        #expect(remoteListing().loading([.servers]).listedTools.count == core.count + Self.serverTools.count)
    }

    @Test func remoteTerminalOffersOnlyServers() {
        let listing = remoteListing()
        #expect(listing.offered == [.servers])
        #expect(!listing.allLoaded)
        #expect(listing.listEntries.last?["inputSchema"]?["properties"]?["enable"]?["items"]?["enum"] == .array([.string("servers")]))
        #expect(listing.loading([.servers]).allLoaded)
        #expect(!listing.loading([.servers]).listEntries.contains { $0["name"] == .string(MCPToolGroup.metaToolName) })
        for group in MCPToolGroup.allCases where group != .servers {
            #expect(listing.toolNames(in: group).isEmpty)
        }
    }

    /// Measured 1,782 and 9,736 bytes.
    @Test(arguments: [(false, 1_800), (true, 9_800)])
    func remoteTerminalListStaysWithinByteBudget(allGroups: Bool, budget: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = remoteListing(allGroups ? Set(MCPToolGroup.allCases) : []).listEntries
        let bytes = try encoder.encode(MCPJSONValue.array(entries)).count
        #expect(bytes <= budget, "\(bytes) bytes")
    }
}
