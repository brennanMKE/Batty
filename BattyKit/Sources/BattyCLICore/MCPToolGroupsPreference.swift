// MCPToolGroupsPreference.swift

import Foundation

/// Settings → Advanced's "Load every MCP tool at start": read by `batty mcp`
/// from the app's defaults domain, written by the app's toggle.
public nonisolated enum MCPToolGroupsPreference {
    public static let loadAllKey = "co.sstools.Batty.mcpLoadAllTools"
    public static let defaultLoadAll = false

    public static func loadAll(defaults: UserDefaults?) -> Bool {
        guard let defaults, defaults.object(forKey: loadAllKey) != nil else { return defaultLoadAll }
        return defaults.bool(forKey: loadAllKey)
    }
}
