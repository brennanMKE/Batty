// SidebarReorder.swift

/// The row moves that turn one Sidebar order into another, for
/// `NSOutlineView.moveItem(at:inParent:to:inParent:)` inside one update block.
nonisolated enum SidebarReorder {
    /// `to` is the position after the item has been taken out at `from`.
    nonisolated struct Move: Equatable {
        let from: Int
        let to: Int
    }

    /// The moves in the order to apply them, or nil when the orders are equal
    /// or don't hold the same items. Each move settles the first index that
    /// still differs. When the next item already belongs there, the item in
    /// its way moves down; otherwise the item that belongs there moves up. So
    /// a Session promoted into the top slots moves up once, and the Session
    /// it displaces moves down once.
    static func moves<ID: Hashable>(from old: [ID], to new: [ID]) -> [Move]? {
        guard old != new, old.count == new.count, Set(old) == Set(new), Set(new).count == new.count else { return nil }
        var order = old
        var moves: [Move] = []
        for index in new.indices where order[index] != new[index] {
            let move: Move
            if order[index + 1] == new[index], let target = new.firstIndex(of: order[index]) {
                move = Move(from: index, to: target)
            } else if let source = order.firstIndex(of: new[index]) {
                move = Move(from: source, to: index)
            } else {
                return nil
            }
            order.insert(order.remove(at: move.from), at: move.to)
            moves.append(move)
        }
        return moves
    }
}
