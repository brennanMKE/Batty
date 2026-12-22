// SavedProjectTabs.swift

import BelfryProtocol
import Foundation

/// A Project's saved Tabs, and the one rule for which of them a terminal of
/// the Project belongs to. A terminal it can't place may be any Tab's: it is
/// never attached, and while it runs no Tab's startup command is typed into a
/// new one.
nonisolated struct SavedProjectTabs: Sendable, Equatable {
    struct Place: Sendable, Equatable {
        var id: UUID
        /// `"<pane>.<tab>"`, as in `batty.slot`.
        var slot: String
        /// As a create sends it for the terminal's description.
        var title: String?
    }

    var places: [Place] = []
    var modifiedAt: Date?

    init(places: [Place] = [], modifiedAt: Date? = nil) {
        self.places = places
        self.modifiedAt = modifiedAt
    }

    @MainActor init(_ project: Project) {
        for (paneIndex, pane) in project.layout.panes.enumerated() where pane.kind == .terminal {
            for (tabIndex, tab) in pane.tabs.enumerated() {
                guard let id = tab.stableID else { continue }
                places.append(Place(id: id, slot: "\(paneIndex).\(tabIndex)", title: RemoteTerminalDescription.normalized(tab.title)))
            }
        }
        modifiedAt = project.modifiedAt
    }

    /// The saved Tab `info` belongs to; nil when that isn't certain.
    /// `remembered` is this Mac's record of it. For an own terminal the record
    /// wins, since only this app changes its tag and the record is written
    /// first; another device's may have been tagged again since.
    func owner(of info: TerminalInfo, isOwn: Bool, remembered: UUID?) -> UUID? {
        let tagged = BelfryTerminalTags.tabID(in: info.tags)
        if let id = isOwn ? remembered ?? tagged : tagged ?? remembered {
            return places.contains { $0.id == id } ? id : nil
        }
        return owner(slot: info.labels[ProjectSlotRequest.slotLabel], createdAt: info.createdAt, description: info.description)
    }

    /// Covers the difference between a server's clock and this Mac's.
    static let clockMargin: TimeInterval = 60

    /// For a terminal from an older version, which has only its position. The
    /// position dates from when its Session opened, so being newer than the
    /// last save doesn't prove it: the title it was created with must also
    /// name the Tab saved there, and no other.
    func owner(slot: String?, createdAt: Date?, description: String?) -> UUID? {
        guard let slot, let createdAt, let modifiedAt, createdAt.timeIntervalSince(modifiedAt) > Self.clockMargin,
              let title = RemoteTerminalDescription.normalized(description) else { return nil }
        let named = places.filter { $0.title == title }
        return named.count == 1 && named[0].slot == slot ? named[0].id : nil
    }
}
