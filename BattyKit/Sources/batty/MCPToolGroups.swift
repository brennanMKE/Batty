// MCPToolGroups.swift

import BattyCLICore
import Foundation

/// Tools an MCP host doesn't see at start-up until an agent loads their group
/// with `batty_tools`. Every other catalog tool is core. Groups are an MCP
/// listing concern only: `batty capabilities` and the CLI stay flat.
nonisolated enum MCPToolGroup: String, CaseIterable, Sendable, Comparable {
    case servers, projects, bells, remote

    var description: String {
        switch self {
        case .servers: "Dev servers, static sites, tailnet sharing"
        case .projects: "Projects and Session backgrounds"
        case .bells: "Reminders, jumping to and clearing Bell Feed rows, muting a Session"
        case .remote: "Open, attach and end terminals on paired servers"
        }
    }

    static func < (lhs: MCPToolGroup, rhs: MCPToolGroup) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    static let membership: [MCPToolGroup: [String]] = [
        .servers: ["server_start", "server_restart", "server_stop", "server_list", "server_wait",
                   "server_serve", "server_share", "server_unshare", "server_tailnet"],
        .projects: ["project_create", "project_edit", "project_list", "project_open",
                    "background_list", "background_apply"],
        .bells: ["session_remind", "reminder_list", "reminder_cancel", "bell_jump", "bell_clear",
                 "session_mute", "session_unmute"],
        .remote: ["remote_open", "remote_attach", "remote_set", "remote_terminate", "terminal_show"],
    ]

    /// The groups with a tool in `catalog`: a group whose tools this build
    /// doesn't list (`remote` without `FeatureFlags.listsRemoteCLI`) is never
    /// named to an MCP host.
    static func offered(in catalog: MCPToolCatalog) -> [MCPToolGroup] {
        allCases.filter { group in membership[group, default: []].contains { catalog.tool(named: $0) != nil } }
    }

    /// Nil for a core tool.
    static func group(ofTool name: String) -> MCPToolGroup? {
        allCases.first { membership[$0]?.contains(name) == true }
    }

    static let metaToolName = "batty_tools"

    /// Hosts that defer tool schemas behind their own tool search: a core
    /// listing saves them no context and costs a `batty_tools` round trip.
    static let everyGroupClientNames: Set<String> = ["claude-code"]

    static func clientGroups(clientName: String?) -> Set<MCPToolGroup> {
        guard let clientName, everyGroupClientNames.contains(clientName) else { return [] }
        return Set(allCases)
    }

    static func metaToolEntry(offered: [MCPToolGroup]) -> MCPJSONValue {
        .object([
            "name": .string(metaToolName),
            "description": .string("Loads more Batty tools by group, or calls any Batty tool by name. `enable` loads groups and returns their tools' schemas; call them directly, or with `call` and `arguments` if they don't appear in your tool list. No arguments: lists the groups."),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "enable": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array(offered.map { .string($0.rawValue) }),
                        ]),
                        "description": .string("Groups to load."),
                    ]),
                    "call": .object([
                        "type": .string("string"),
                        "description": .string("A Batty tool name to run, loaded or not."),
                    ]),
                    "arguments": .object([
                        "type": .string("object"),
                        "description": .string("Arguments for call."),
                    ]),
                ]),
            ]),
            "annotations": .object(["openWorldHint": .bool(false)]),
        ])
    }

    static func startupGroups(allToolsFlag: Bool, defaults: UserDefaults?) -> Set<MCPToolGroup> {
        allToolsFlag || MCPToolGroupsPreference.loadAll(defaults: defaults) ? Set(allCases) : []
    }
}

/// The tools `tools/list` serves for a set of loaded groups. In a remote
/// terminal it leaves out the tools whose verbs are refused there.
nonisolated struct MCPToolListing: Sendable {
    let catalog: MCPToolCatalog
    let loaded: Set<MCPToolGroup>
    var remoteTerminal = false
    var channelIsBuilt = RemoteVerbTable.channelIsBuilt

    func loading(_ groups: some Sequence<MCPToolGroup>) -> MCPToolListing {
        MCPToolListing(catalog: catalog, loaded: loaded.union(groups), remoteTerminal: remoteTerminal, channelIsBuilt: channelIsBuilt)
    }

    /// The groups with a tool to list.
    var offered: [MCPToolGroup] { MCPToolGroup.offered(in: catalog).filter { !toolNames(in: $0).isEmpty } }

    var allLoaded: Bool { Set(offered).isSubset(of: loaded) }

    var unloadedGroups: [MCPToolGroup] { offered.filter { !loaded.contains($0) } }

    /// The tools that loading `group` lists, in `membership`'s order.
    func toolNames(in group: MCPToolGroup) -> [String] {
        MCPToolGroup.membership[group, default: []].filter(isAvailable)
    }

    private func isAvailable(_ name: String) -> Bool {
        guard let tool = catalog.tool(named: name) else { return false }
        guard remoteTerminal else { return !RemoteVerbTable.onlyInRemoteTerminal.contains(tool.verb.name) }
        // The verb's own mark also covers what the user's Batty can't do, and verbs of a newer `batty`
        // that the table here doesn't know.
        guard tool.verb.remoteTerminal != .refused else { return false }
        return channelIsBuilt || RemoteVerbTable.rules[tool.verb.name] == nil || RemoteVerbTable.works(tool.verb.name, channelIsBuilt: false)
    }

    /// In a remote terminal the `remote` group has none of the tools its description names.
    func description(of group: MCPToolGroup) -> String {
        remoteTerminal && group == .remote ? "Showing the user another terminal of this server" : group.description
    }

    func isListed(_ name: String) -> Bool {
        guard isAvailable(name) else { return false }
        guard let group = MCPToolGroup.group(ofTool: name) else { return true }
        return loaded.contains(group)
    }

    var listedTools: [MCPTool] { catalog.tools.filter { isListed($0.name) }.map(shown) }

    /// `tool` as it is listed here.
    func shown(_ tool: MCPTool) -> MCPTool { remoteTerminal && channelIsBuilt ? catalog.remoteVersion(of: tool) : tool }

    var listEntries: [MCPJSONValue] {
        let entries = listedTools.map(\.listEntry)
        return allLoaded ? entries : entries + [MCPToolGroup.metaToolEntry(offered: offered)]
    }
}
