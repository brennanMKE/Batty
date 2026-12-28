// RemoteTerminalListCursor.swift

import Foundation

/// Where the arrows stop in the Remote Terminals list, and what becomes of the
/// selection when a section is collapsed. Made anew from what is listed now, for
/// each update of the view and each key.
nonisolated struct RemoteTerminalListCursor: Equatable {
    enum Selection: Hashable {
        /// By `RemoteTerminalListModel.Row.id`.
        case row(String)
        case header(RemoteTerminalSection)
    }

    struct Section: Equatable {
        var section: RemoteTerminalSection
        var rows: [String]
        var isCollapsed: Bool
    }

    let sections: [Section]
    /// Then every section is open, and no header can be selected.
    var isSearching = false

    /// The rows that show, and the header of each collapsed section, which has no other stop.
    var stops: [Selection] {
        sections.flatMap { $0.isCollapsed ? [.header($0.section)] : $0.rows.map(Selection.row) }
    }

    /// `selection`, if it shows. A row that moved into a collapsed section or
    /// went away doesn't, and then no key acts on it. A header stays selected
    /// when its section opens.
    func current(_ selection: Selection?) -> Selection? {
        switch selection {
        case nil: nil
        case .row(let id)?: sections.contains { !$0.isCollapsed && $0.rows.contains(id) } ? selection : nil
        case .header(let section)?: !isSearching && sections.contains { $0.section == section } ? selection : nil
        }
    }

    func isCollapsed(_ section: RemoteTerminalSection) -> Bool {
        sections.first { $0.section == section }?.isCollapsed ?? false
    }

    /// The section of the selected row or header.
    func section(of selection: Selection?) -> RemoteTerminalSection? {
        switch current(selection) {
        case nil: nil
        case .row(let id)?: section(ofRow: id)
        case .header(let section)?: section
        }
    }

    private func section(ofRow id: String) -> RemoteTerminalSection? {
        sections.first { $0.rows.contains(id) }?.section
    }

    /// One stop down or up from `selection`; from none, the first or the last one.
    func next(from selection: Selection?, down: Bool) -> Selection? {
        let stops = stops
        guard !stops.isEmpty else { return nil }
        let current = current(selection)
        if case .header(let section)? = current, let place = sections.firstIndex(where: { $0.section == section }), !sections[place].isCollapsed {
            // The header of an open section isn't a stop: its first row is below it.
            if down { return sections[place].rows.first.map(Selection.row) ?? current }
            let before = RemoteTerminalListCursor(sections: Array(sections[..<place]), isSearching: isSearching).stops
            return before.last ?? current
        }
        guard let index = current.flatMap({ stops.firstIndex(of: $0) }) else { return down ? stops.first : stops.last }
        return stops[down ? min(index + 1, stops.count - 1) : max(index - 1, 0)]
    }

    /// The selection when `section` collapses. Its header takes a row's place, so
    /// that no key reaches a row that doesn't show.
    func selection(_ selection: Selection?, collapsing section: RemoteTerminalSection) -> Selection? {
        guard case .row(let id)? = selection, self.section(ofRow: id) == section else { return selection }
        return .header(section)
    }

    /// The selection when a search ends: a match that was shown can be in a collapsed section.
    func selectionAfterSearch(_ selection: Selection?) -> Selection? {
        guard case .row(let id)? = selection, let section = section(ofRow: id), isCollapsed(section) else { return selection }
        return .header(section)
    }
}
