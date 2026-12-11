// RemoteOptionalGroup.swift

/// Whether a server fills an optional field group: the subscription's
/// `opened.groups` names it, or the server's capabilities list it. Either one
/// is the contract; without both, a missing field means the server predates
/// it, and a value that arrives anyway is not trusted.
public nonisolated enum RemoteOptionalGroup {
    public static func isOffered(_ group: String, capability: String, groups: [String], capabilities: [String]?) -> Bool {
        groups.contains(group) || capabilities?.contains(capability) == true
    }
}
