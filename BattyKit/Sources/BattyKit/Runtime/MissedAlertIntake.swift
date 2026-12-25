// MissedAlertIntake.swift

import Foundation
import HostProtocol

/// What a restored Tab's terminal says about the time Batty was closed.
nonisolated enum MissedAlertReport: Sendable, Equatable {
    /// Nil when nothing rang, or when nobody can say.
    case answered(MissedAlerts?)
    /// Its server can't be asked now. It may still answer later.
    case waits
}

/// Holds back the banners for what rang while Batty was closed until every
/// restored Tab of the helper, or of one server, has answered, so that many
/// Tabs give one notification. Their Bell Feed rows don't wait.
@MainActor
struct MissedAlertIntake {
    enum Source: Hashable {
        case helper
        case server(pin: String)
    }

    struct Row: Equatable {
        var id: UUID
        var seen: Bool
    }

    private struct Batch {
        var expected: Set<UUID>
        var rows: [Row] = []
    }

    private var batches: [Source: Batch] = [:]
    /// The rows that this launch's notification stands for.
    var announced: [Row] = []

    /// `tabIDs` will each answer.
    mutating func expect(_ tabIDs: Set<UUID>, from source: Source) {
        guard !tabIDs.isEmpty else { return }
        batches[source, default: Batch(expected: [])].expected.formUnion(tabIDs)
    }

    /// Whether a row of `source` leaves its banner to the batch.
    func isCollecting(_ source: Source) -> Bool { batches[source] != nil }

    /// Tab `tabID` answered, and `row` is what it added to the Bell Feed.
    /// Returns the rows to notify about now. Tabs that `isOpen` doesn't know
    /// any more aren't waited for.
    mutating func note(_ report: MissedAlertReport, row: Row?, tabID: UUID, from source: Source, isOpen: (UUID) -> Bool) -> [Row] {
        guard var batch = batches[source] else { return [] }
        if let row { batch.rows.append(row) }
        if case .answered = report { batch.expected.remove(tabID) }
        batch.expected = batch.expected.filter(isOpen)
        guard batch.expected.isEmpty || report == .waits else {
            batches[source] = batch
            return []
        }
        let rows = batch.rows
        batch.rows = []
        batches[source] = batch.expected.isEmpty ? nil : batch
        return rows
    }
}

extension AppStateStore {
    /// The Tabs that will say whether they rang while Batty was closed.
    func expectMissedAlerts(fromHelper tabIDs: Set<UUID>) {
        missedAlerts.expect(tabIDs, from: .helper)
    }

    /// The same for the restored remote Tabs. One without a saved place can't say.
    func expectMissedAlertsFromServers() {
        let tabs = remoteTabs().compactMap(\.remoteBridge).filter { $0.persistedAlertPosition != nil }
        for (pin, bridges) in Dictionary(grouping: tabs, by: \.server.pin) {
            missedAlerts.expect(Set(bridges.map(\.tabID)), from: .server(pin: pin))
        }
    }

    func receiveMissedAlerts(_ report: MissedAlertReport, from tab: TabRuntime) {
        let source = tab.remoteBridge.map { MissedAlertIntake.Source.server(pin: $0.server.pin) } ?? .helper
        var row: MissedAlertIntake.Row?
        if case .answered(let missed?) = report {
            row = recordMissedAlerts(missed, forTabID: tab.id, banner: !missedAlerts.isCollecting(source))
                .map { MissedAlertIntake.Row(id: $0.id, seen: $0.seen) }
        }
        let rows = missedAlerts.note(report, row: row, tabID: tab.id, from: source) { window(holdingTab: $0) != nil }
        postMissedAlerts(rows)
    }

    /// One Tab gets its own banner, more get one for all of them, which also
    /// takes the place of what an earlier batch posted. With Batty in front the
    /// rows and badges are in view.
    func postMissedAlerts(_ rows: [MissedAlertIntake.Row]) {
        guard !isBattyActiveProvider() else { return }
        // Not for a row that the user dealt with meanwhile.
        let isWaiting = { [bellFeed] (row: MissedAlertIntake.Row) in bellFeed.entries.contains { $0.id == row.id && $0.seen == row.seen } }
        let new = rows.filter(isWaiting)
        guard !new.isEmpty else { return }
        missedAlerts.announced = missedAlerts.announced.filter(isWaiting) + new
        let ids = Set(missedAlerts.announced.map(\.id))
        let waiting = bellFeed.entries.filter { ids.contains($0.id) }
        guard let newest = waiting.max(by: { $0.timestamp < $1.timestamp }) else { return }
        if waiting.count == 1 {
            postOwnBanner(for: newest)
        } else {
            postMissedSummary(of: waiting, newest: newest)
        }
    }

    static func missedAlertsMessage(tabCount: Int, bundle: Bundle = .main, locale: Locale = .autoupdatingCurrent) -> String {
        String(localized: "\(tabCount) tabs rang while Batty was closed.", bundle: bundle, locale: locale)
    }
}
