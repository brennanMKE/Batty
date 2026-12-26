// RunningProjectItem.swift

import Foundation

/// A running Project in a menu. No count and no time, since a change of either
/// would update the whole menu bar (`docs/swiftui-observation-rules.md`).
struct RunningProjectItem: Equatable, Identifiable {
    /// The same Project can run on two servers.
    let id: ProjectRunKey
    let name: String
    let systemImage: String
    let server: String
    /// A Session here shows it, and an attach comes back to that.
    let isOpen: Bool

    var isOn: String { String(localized: "on \(server)", comment: "File › Attach Project: below a Project's name; the argument is the name of the server it runs on") }

    static func sorted(_ items: [RunningProjectItem]) -> [RunningProjectItem] {
        items.sorted { a, b in
            for (x, y) in [(a.name, b.name), (a.server, b.server)] {
                switch x.localizedStandardCompare(y) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return (a.id.pin, a.id.projectID.uuidString) < (b.id.pin, b.id.projectID.uuidString)
        }
    }
}
