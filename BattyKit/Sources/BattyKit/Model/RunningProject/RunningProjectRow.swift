// RunningProjectRow.swift

import BelfryProtocol
import Foundation

/// A Project that runs on a paired server, as the server lists it (`RunList`).
/// Everything in it came over the network: it is cleaned and limited here, and
/// it never comes from a terminal's labels, which a program can write.
struct RunningProjectRow: Equatable, Identifiable {
    /// A client that controls some of its terminals. Batty and Batty Beta on
    /// one Mac have the same key.
    struct Controller: Equatable {
        var name: String
        var keyHash: String?
    }

    /// As many as a server keeps.
    static let most = ProjectRuns.maxRuns
    /// No SF Symbol's name is as long.
    private static let longestSymbolName = 128

    /// The same Project can run on two servers.
    var id: ProjectRunKey
    var runID: String
    /// Nil when the server gave none that can be shown.
    var givenName: String?
    var color: SessionColor
    var customColorHex: String?
    var symbol: ProjectSymbol
    var customSymbolName: String?
    var isEnding: Bool
    var runningTerminals: Int
    var controllers: [Controller]

    var name: String { givenName ?? String(localized: "Unnamed Project", comment: "A Project that runs on a server, whose name can't be shown") }

    /// The Projects that run on the server `pin`, one row each, by name. One
    /// that is over, or has no running terminal, has none.
    static func rows(from list: RunList, pin: String) -> [RunningProjectRow] {
        var seen: Set<UUID> = []
        var rows: [RunningProjectRow] = []
        for run in list.runs where rows.count < most {
            guard run.state.isLive, run.members.running > 0, !run.id.isEmpty,
                  let projectID = ProjectRuns.normalizedID(run.projectId).flatMap(UUID.init(uuidString:)), seen.insert(projectID).inserted else { continue }
            rows.append(RunningProjectRow(run, id: ProjectRunKey(projectID: projectID, pin: pin)))
        }
        return rows.sorted { a, b in
            switch a.name.localizedStandardCompare(b.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: a.id.projectID.uuidString < b.id.projectID.uuidString
            }
        }
    }

    private init(_ run: RunSummary, id: ProjectRunKey) {
        self.id = id
        runID = run.id
        givenName = RunText.name(run.name)
        (color, customColorHex) = ProjectAppearance.resolve(color: .blue, customHex: run.color.flatMap(Self.hex))
        let symbolName = [run.icon?.symbol, run.icon?.fallback].compactMap(\.self).first { $0.utf8.count <= Self.longestSymbolName && ProjectSymbol.exists($0) }
        (symbol, customSymbolName) = ProjectAppearance.resolve(symbol: .default, customName: symbolName)
        isEnding = run.state == .ending
        runningTerminals = run.members.running
        controllers = (run.connected ?? []).compactMap { connection in
            RunText.name(connection.name).map { name in
                let key: String? = if case .device(_, let hash)? = connection.controlledBy { hash } else { nil }
                return Controller(name: name, keyHash: key)
            }
        }
    }

    /// Only `#RRGGBB`, as Belfry's format has it.
    private static func hex(_ text: String) -> String? {
        text.utf8.count == 7 && text.hasPrefix("#") ? ProjectAppearance.normalizedHex(text) : nil
    }
}
