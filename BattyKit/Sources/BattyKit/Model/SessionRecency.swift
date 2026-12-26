// SessionRecency.swift

import Foundation

/// The Sessions in the order the user last had them in front of them, the
/// newest first. In memory only: after a relaunch it fills again.
nonisolated struct SessionRecency: Equatable, Sendable {
    private(set) var ids: [UUID] = []

    mutating func note(_ id: UUID) {
        guard ids.first != id else { return }
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
    }

    mutating func remove(_ id: UUID) {
        ids.removeAll { $0 == id }
    }
}
