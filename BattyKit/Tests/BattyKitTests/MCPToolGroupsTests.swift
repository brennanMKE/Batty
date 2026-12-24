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

    /// As `remoteOn`, with `terminal show`.
    nonisolated static let showOn = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true, terminalShow: true)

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
        let names = Set(self.catalog(Self.showOn).tools.map(\.name))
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

    private func remoteListing(_ groups: Set<MCPToolGroup> = [], channel: Bool = false, flags: FeatureFlags = remoteOn) -> MCPToolListing {
        MCPToolListing(catalog: catalog(flags), loaded: groups, remoteTerminal: true, channelIsBuilt: channel)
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

    /// Every verb of the channel, and nothing else, comes with it.
    @Test func aChannelListsItsOwnTools() {
        let all = Set(MCPToolGroup.allCases)
        func names(_ listing: MCPToolListing) -> Set<String> { Set(listing.listedTools.map(\.name)) }
        let own = Set(RemoteVerbTableTests.channelClient.map { $0.replacingOccurrences(of: " ", with: "_") })
        #expect(names(remoteListing(all, channel: true)).subtracting(names(remoteListing(all))) == own)
        let core: Set<String> = ["id", "list", "session_info", "session_rename", "session_set", "tab_rename"]
        #expect(names(remoteListing(channel: true)).subtracting(names(remoteListing())) == core)
        #expect(remoteListing(channel: true).offered == [.servers, .projects, .bells])
        #expect(remoteListing(channel: true).loading([.bells]).channelIsBuilt)
    }

    /// The list leaves out exactly the options that the command refuses there, so the two can't
    /// drift apart. `on` is never a parameter.
    @Test func aChannelListsOnlyWhatCanBeSent() throws {
        let catalog = catalog(Self.remoteOn)
        let listed = Dictionary(uniqueKeysWithValues: remoteListing(Set(MCPToolGroup.allCases), channel: true).listedTools.map { ($0.name, $0) })
        // What an option can't be without.
        let companions: [String: [String: MCPJSONValue]] = [
            "background-set": ["background-image": .string("x")], "background-image": ["background-set": .string("x")],
            "remote-root": ["remote": .string("x")], "opens-on": ["remote": .string("x")], "session": ["from-session": .bool(true)],
        ]
        for (path, required) in [("project create", ["from-session": .bool(true)]), ("project edit", ["target": .string("Site")]), ("background apply", [:])] as [(String, [String: MCPJSONValue])] {
            let name = MCPToolCatalog.toolName(forVerbPath: path)
            let verb = try #require(catalog.verb(forToolName: name))
            var refused: Set<String> = []
            for (key, property) in verb.inputSchema.properties where !MCPToolCatalog.hiddenKeys(verb).contains(key) && required[key] == nil {
                let value: MCPJSONValue = switch property.type {
                case "boolean": .bool(true)
                case "integer": .int(50)
                case "array": .array([.string("x")])
                default: ["session", "tab", "pane"].contains(key) ? .string(UUID().uuidString) : .string(property.enumValues?.last ?? "x")
                }
                let companion = path == "background apply" && ["pane", "session", "tab"].contains(key) ? ["opacity": .int(50)] : companions[key] ?? [:]
                let arguments = required.merging(companion) { $1 }.merging([key: key == "color-hex" ? .string("#112233") : key == "remote-root" ? .string("~/x") : value]) { $1 }
                // `from-session` rules it out already when the command is read.
                if verb.inputSchema.conflicts.contains(where: { $0.kind == .mutuallyExclusive && $0.parameters?.contains(key) == true && $0.parameters?.contains(where: { required[$0] != nil }) == true }) {
                    refused.insert(key)
                    continue
                }
                let command = try BattyCLI.parseAsRoot(catalog.arguments(forToolName: name, callArguments: arguments).filter { $0 != "--json" })
                do {
                    _ = try #require(command as? any ChannelCommand).channelRequest()
                } catch let error as ChannelCommandError {
                    #expect(error.message.contains("isn't available from a remote terminal"), "\(path) \(key): \(error.message)")
                    refused.insert(key)
                }
            }
            #expect(MCPRemoteTools.unavailable[path] == refused, "\(path)")
            let tool = try #require(listed[name])
            guard case let .object(properties)? = tool.inputSchema["properties"] else { throw CancellationError() }
            #expect(Set(properties.keys) == Set(verb.inputSchema.properties.keys).subtracting(MCPToolCatalog.hiddenKeys(verb)).subtracting(refused))
            for key in refused { #expect(!tool.description.contains("`\(key)`") && !tool.description.contains("--\(key)"), "\(path) \(key)") }
        }
        #expect(listed["project_create"]?.inputSchema["properties"]?["opens-on"]?["enum"] == .array([.string("remote")]))
        // Without a channel, and outside a remote terminal, nothing is left out.
        #expect(MCPToolListing(catalog: catalog, loaded: Set(MCPToolGroup.allCases)).listedTools == catalog.tools)
    }

    @Test func terminalShowIsListedOnlyInARemoteTerminal() {
        let all = Set(MCPToolGroup.allCases)
        func names(_ listing: MCPToolListing) -> Set<String> { Set(listing.listedTools.map(\.name)) }
        let on = remoteListing(all, channel: true, flags: Self.showOn)
        #expect(names(on).subtracting(names(remoteListing(all, channel: true))) == ["terminal_show"])
        #expect(names(remoteListing(all, flags: Self.showOn)) == names(remoteListing(all)))
        #expect(remoteListing(flags: Self.showOn).offered == [.servers])
        #expect(remoteListing(channel: true, flags: Self.showOn).offered == MCPToolGroup.allCases)
        #expect(on.toolNames(in: .remote) == ["terminal_show"])
        #expect(on.description(of: .remote).contains("this server"))

        // On this Mac the lists, and so their budgets, are as without it.
        for groups in [[], all] {
            let local = MCPToolListing(catalog: catalog(Self.showOn), loaded: groups)
            #expect(local.listEntries == MCPToolListing(catalog: catalog(Self.remoteOn), loaded: groups).listEntries)
            #expect(local.description(of: .remote) == MCPToolGroup.remote.description)
        }
    }

    /// Measured 5,412 and 24,410 bytes. At start only the group's name is added. With every group the
    /// tool itself doesn't fit the 23,600 that the list had left 170 bytes of.
    @Test(arguments: [(false, 5_500), (true, 24_500)])
    func remoteChannelListWithTerminalShowStaysWithinByteBudget(allGroups: Bool, budget: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = remoteListing(allGroups ? Set(MCPToolGroup.allCases) : [], channel: true, flags: Self.showOn).listEntries
        let bytes = try encoder.encode(MCPJSONValue.array(entries)).count
        print("MCP remote list with terminal_show: \(bytes) bytes")
        #expect(bytes <= budget, "\(bytes) bytes")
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

    /// Measured 5,403 and 23,430 bytes.
    @Test(arguments: [(false, 5_500), (true, 23_600)])
    func remoteChannelListStaysWithinByteBudget(allGroups: Bool, budget: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let entries = remoteListing(allGroups ? Set(MCPToolGroup.allCases) : [], channel: true).listEntries
        let bytes = try encoder.encode(MCPJSONValue.array(entries)).count
        #expect(bytes <= budget, "\(bytes) bytes")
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
