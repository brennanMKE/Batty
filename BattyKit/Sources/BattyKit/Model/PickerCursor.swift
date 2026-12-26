// PickerCursor.swift

/// The selected row of a searchable list, and the search it was selected in.
/// Another search starts at its first row, also when a key comes before the
/// update that follows the last letter.
nonisolated struct PickerCursor: Equatable {
    var query = ""
    var index = 0
    /// The row itself, for a list whose rows move under the user, as when an
    /// agent gives its Tab a new title.
    var id: String?

    func index(for query: String) -> Int { query == self.query ? index : 0 }

    func index(for query: String, in ids: [String]) -> Int {
        guard query == self.query else { return 0 }
        return id.flatMap { ids.firstIndex(of: $0) } ?? index
    }

    /// Around the ends. Nil in an empty list.
    func moved(_ delta: Int, count: Int, query: String) -> PickerCursor? {
        guard count > 0 else { return nil }
        return PickerCursor(query: query, index: (index(for: query) + delta + count) % count)
    }

    func moved(_ delta: Int, in ids: [String], query: String) -> PickerCursor? {
        guard !ids.isEmpty else { return nil }
        let index = (index(for: query, in: ids) + delta + ids.count) % ids.count
        return PickerCursor(query: query, index: index, id: ids[index])
    }

    /// For the update that follows a change of the search. An arrow key can
    /// have moved the cursor in the new search before it.
    mutating func searchChanged(to query: String, first id: String? = nil) {
        if query != self.query { self = PickerCursor(query: query, id: id) }
    }
}
