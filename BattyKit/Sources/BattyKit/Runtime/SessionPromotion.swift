// SessionPromotion.swift

import Foundation

/// The Sidebar reorder rule behind "Move sessions you work in into the top 5"
/// (#0960). A Session worked in below the top slots takes the slot of the
/// least recently worked top Session, which moves to just below the top
/// slots; every other Session keeps its relative order, so the top slots
/// never reorder among themselves.
nonisolated enum SessionPromotion {
    static let topCount = 5
    static let dwellInterval: Duration = .seconds(10)

    /// The index of the Session that the Sidebar's separator goes under
    /// (#0967), or nil while the setting is off or no Session is below the
    /// top slots.
    static func separatorIndex(sessionCount: Int, isOn: Bool, topCount: Int = topCount) -> Int? {
        isOn && sessionCount > topCount ? topCount - 1 : nil
    }

    /// The new order, or nil when nothing moves: `id` is absent, already in
    /// the top `topCount`, or there are no more Sessions than top slots.
    /// A top Session with no recorded work counts as older than any with
    /// one; ties go to the Session nearest the bottom of the top slots.
    static func reorder(
        _ ids: [UUID],
        promoting id: UUID,
        lastWorked: [UUID: Date],
        topCount: Int = topCount
    ) -> [UUID]? {
        guard ids.count > topCount,
              let source = ids.firstIndex(of: id),
              source >= topCount else { return nil }
        var victimIndex = topCount - 1
        var victimDate = lastWorked[ids[victimIndex]] ?? .distantPast
        for index in stride(from: topCount - 2, through: 0, by: -1) {
            let date = lastWorked[ids[index]] ?? .distantPast
            if date < victimDate {
                victimIndex = index
                victimDate = date
            }
        }
        let victim = ids[victimIndex]
        var top = Array(ids[0..<topCount])
        top[victimIndex] = id
        let rest = ids[topCount...].filter { $0 != id }
        return top + [victim] + rest
    }
}
