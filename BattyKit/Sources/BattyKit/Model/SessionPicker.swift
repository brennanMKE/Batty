// SessionPicker.swift

import Foundation

/// One Session in the Session picker.
struct SessionPickerRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let systemName: String
    let color: SessionColor
    /// Nil for a Session on this Mac.
    var server: String?
    /// Abbreviated with `~`, on the server for a remote Tab.
    var folder: String?
    /// Filled only while there is a query, which is what they are for.
    var tabTitles: [String] = []
    var unseenBellCount = 0
    /// The title of the Window the Session is in, when that isn't the
    /// picker's own.
    var windowTitle: String?
    var isCurrent = false
    /// The Tab title that matched, when nothing else of the row did.
    var matchedTab: String?

    /// The line under the title: the Tab that matched, else the server and
    /// the folder.
    var detail: String? {
        if let matchedTab {
            return String(localized: "Tab: \(matchedTab)", comment: "Session picker: the row matched by the title of this Tab")
        }
        let parts = [server, folder].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    var accessibilityValue: String {
        var parts: [String] = []
        if isCurrent { parts.append(SessionPicker.currentLabel) }
        if let detail { parts.append(detail) }
        if unseenBellCount > 0 {
            parts.append(String(localized: "\(unseenBellCount) unread", comment: "Session picker, VoiceOver: how many unread bells the Session has"))
        }
        if let windowTitle { parts.append(SessionPicker.windowLabel(windowTitle)) }
        return parts.joined(separator: ", ")
    }
}

/// The order and the search of the Session picker.
enum SessionPicker {
    /// The selected row, and the search it was selected in: it says nothing
    /// about another search.
    struct Selection: Equatable {
        var query = ""
        var id: UUID?

        func id(for query: String) -> UUID? { query == self.query ? id : nil }
    }

    static var currentLabel: String {
        String(localized: "Current", comment: "Session picker: marks the Session the user is in")
    }

    static func windowLabel(_ title: String) -> String {
        String(localized: "Window \u{201C}\(title)\u{201D}", comment: "Session picker: the title of the other Window that has the Session")
    }

    /// The last used Session first, then those not used since the launch in
    /// the order given, and `current` last, so Return without a search goes
    /// back to the Session before.
    static func ordered(_ ids: [UUID], recency: [UUID], current: UUID?) -> [UUID] {
        let known = Set(ids)
        let used = recency.filter { known.contains($0) }
        let usedIDs = Set(used)
        let rest = ids.filter { !usedIDs.contains($0) }
        let others = (used + rest).filter { $0 != current }
        return others + ids.filter { $0 == current }
    }

    /// The rows that match, the best first; rows that match equally well keep
    /// their order. A Tab title counts less than the Session's own title,
    /// server and folder, and folder, server and Tab match only as a whole:
    /// almost any few letters are scattered somewhere in a long path.
    static func filter(_ rows: [SessionPickerRow], query: String) -> [SessionPickerRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.enumerated()
            .compactMap { offset, row in match(row, query: query).map { (offset: offset, row: $0.row, score: $0.score) } }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset }
            .map(\.row)
    }

    private static func match(_ row: SessionPickerRow, query: String) -> (row: SessionPickerRow, score: Int)? {
        func contains(_ text: String?) -> Bool { text.map { FuzzyMatcher.score(query, in: $0) >= 2 } ?? false }
        let title = FuzzyMatcher.score(query, in: row.title)
        if title == 3 { return (row, 6) }
        if title == 2 { return (row, 5) }
        if contains(row.server) || contains(row.folder.map { ($0 as NSString).lastPathComponent }) { return (row, 4) }
        if contains(row.folder) { return (row, 3) }
        if let tab = row.tabTitles.first(where: { contains($0) }) {
            var row = row
            row.matchedTab = tab
            return (row, 2)
        }
        return title == 1 ? (row, 1) : nil
    }

    /// The row that Return chooses: the one the user moved to, or the first
    /// when there is none or it is gone, because its Session closed or the
    /// search no longer finds it.
    static func selected(_ id: UUID?, in rows: [SessionPickerRow]) -> SessionPickerRow? {
        rows.first { $0.id == id } ?? rows.first
    }

    /// The row `delta` away from the selected one, around the ends.
    static func moved(_ delta: Int, from id: UUID?, in rows: [SessionPickerRow]) -> SessionPickerRow? {
        guard let selected = selected(id, in: rows), let index = rows.firstIndex(where: { $0.id == selected.id }) else { return nil }
        return rows[(index + delta + rows.count) % rows.count]
    }
}
