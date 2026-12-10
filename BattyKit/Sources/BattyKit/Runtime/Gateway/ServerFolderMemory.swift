// ServerFolderMemory.swift

import Foundation

/// The folders Git Status read on each server, newest first. Stored as typed:
/// no `~` expansion and no resolution on this Mac. Device state: never synced.
nonisolated enum ServerFolderMemory {
    static let recentFoldersByServerKey = "co.sstools.Batty.gitStatus.recentFoldersByServer"
    static let maxCount = 10

    static func recentFolders(forPin pin: String, defaults: UserDefaults) -> [String] {
        all(defaults)[pin] ?? []
    }

    /// Moves `folder` to the front of the server's list. Writes only when the
    /// list changes.
    static func record(pin: String, folder: String, defaults: UserDefaults) {
        let folder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty else { return }
        var all = all(defaults)
        let before = all[pin] ?? []
        let key = ServerFolderCompletion.comparisonKey(folder)
        var list = before.filter { ServerFolderCompletion.comparisonKey($0) != key }
        list.insert(folder, at: 0)
        if list.count > maxCount { list.removeLast(list.count - maxCount) }
        guard list != before else { return }
        all[pin] = list
        defaults.set(all, forKey: recentFoldersByServerKey)
    }

    private static func all(_ defaults: UserDefaults) -> [String: [String]] {
        defaults.dictionary(forKey: recentFoldersByServerKey) as? [String: [String]] ?? [:]
    }
}
