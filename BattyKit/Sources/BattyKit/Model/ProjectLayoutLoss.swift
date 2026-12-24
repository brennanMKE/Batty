// ProjectLayoutLoss.swift

import BattyXPCCore
import Foundation

/// The Panes and Tabs of one layout that another doesn't have.
struct ProjectLayoutLoss: Equatable {
    /// Kinds in Pane order, one for each Pane.
    var panes: [PaneContentKind] = []
    /// Each Tab's title, or else its folder; nil for an untitled Tab in the
    /// Project's folder.
    var tabs: [String?] = []

    var isEmpty: Bool { panes.isEmpty && tabs.isEmpty }

    static let shownNames = 3

    /// "1 Pane (Git Status) and 2 Tabs", for the CLI, which isn't localized.
    var summary: String {
        var parts: [String] = []
        if !panes.isEmpty { parts.append("\(panes.count) \(panes.count == 1 ? "Pane" : "Panes") (\(kindNames))") }
        if !tabs.isEmpty { parts.append("\(tabs.count) \(tabs.count == 1 ? "Tab" : "Tabs")") }
        return parts.joined(separator: " and ")
    }

    /// The same for the Project Editor.
    var localizedSummary: String {
        var parts: [String] = []
        if panes.count == 1 {
            parts.append(String(localized: "1 Pane (\(kindNames))", comment: "Project Editor: a part of a list of what a save would remove; the argument is the Pane's kind"))
        } else if panes.count > 1 {
            parts.append(String(localized: "\(panes.count) Panes (\(kindNames))", comment: "Project Editor: a part of a list of what a save would remove; the second argument lists the Panes' kinds"))
        }
        if tabs.count == 1 {
            parts.append(String(localized: "1 Tab", comment: "Project Editor: a part of a list of what a save would remove"))
        } else if tabs.count > 1 {
            parts.append(String(localized: "\(tabs.count) Tabs", comment: "Project Editor: a part of a list of what a save would remove"))
        }
        return parts.formatted(.list(type: .and))
    }

    /// The Tabs' names in quotes, at most `shownNames`, then how many more
    /// there are. Nil when no Tab has a name.
    var localizedTabNames: String? {
        let names = tabs.compactMap { $0 }.prefix(Self.shownNames).map { "\u{201C}\($0.components(separatedBy: .newlines).joined(separator: " "))\u{201D}" }
        guard !names.isEmpty else { return nil }
        let more = tabs.count - names.count
        let list = names.joined(separator: ", ")
        guard more > 0 else { return list }
        return String(localized: "\(list) and \(more) more", comment: "Project Editor: names of Tabs that a save would remove, and how many are not named")
    }

    private var kindNames: String {
        var seen: [PaneContentKind] = []
        for kind in panes where !seen.contains(kind) { seen.append(kind) }
        return seen.map(\.displayName).joined(separator: ", ")
    }
}

extension ProjectLayout {
    /// The Panes and Tabs of this layout that `other` doesn't have. Panes are
    /// counted by kind. A Tab is matched by title and folder, then by title,
    /// then by folder, then with another untitled one, so a Tab that was only
    /// renamed or changed folder isn't missing. `matchingNamesOnly` leaves out
    /// the last two.
    func missing(from other: ProjectLayout, matchingNamesOnly: Bool = false) -> ProjectLayoutLoss {
        var loss = ProjectLayoutLoss()
        var kinds = other.panes.map(\.kind)
        for kind in panes.map(\.kind) {
            if let index = kinds.firstIndex(of: kind) { kinds.remove(at: index) } else { loss.panes.append(kind) }
        }
        var pool = other.panes.flatMap(\.tabs)
        var left = panes.flatMap(\.tabs)
        let matches: [(ProjectTab, ProjectTab) -> Bool] = [
            { $0.placeKey == $1.placeKey },
            { $0.titleText != nil && $0.titleText == $1.titleText },
            { $0.workingDirectory == $1.workingDirectory },
            { $0.titleText == nil && $1.titleText == nil },
        ]
        for isMatch in matchingNamesOnly ? Array(matches.prefix(2)) : matches {
            left = left.filter { tab in
                guard let index = pool.firstIndex(where: { isMatch(tab, $0) }) else { return true }
                pool.remove(at: index)
                return false
            }
        }
        loss.tabs = left.map { $0.titleText ?? ($0.workingDirectory == "." ? nil : $0.workingDirectory) }
        return loss
    }
}
