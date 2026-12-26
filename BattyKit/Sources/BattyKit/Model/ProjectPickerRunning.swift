// ProjectPickerRunning.swift

import SwiftUI

/// What the Open Project picker knows of the Projects on one paired server.
struct ProjectPickerServer: Equatable {
    let pin: String
    let name: String
    let status: RunningProjects.Status
    /// The server's last word, also while it can't be asked.
    var rows: [RunningProjectRow] = []
    /// Those that a Session here shows already.
    var openHere: Set<ProjectRunKey> = []
    /// Something ran there since Batty was opened.
    var hadRuns = false
    /// The server isn't known to refuse this Mac every End.
    var mayEnd = true
}

/// What is selected in the picker. A running Project has the key of its server
/// too: the same Project can run on two servers, and be saved here to open
/// somewhere else.
enum ProjectPickerSelection: Hashable {
    case project(UUID)
    case run(ProjectRunKey)
}

/// A Project under "Running on …".
struct ProjectPickerRun: Equatable, Identifiable {
    let id: ProjectRunKey
    let name: String
    let color: SessionColor
    let customColorHex: String?
    let symbol: ProjectSymbol
    let customSymbolName: String?
    let server: String
    let isSaved: Bool
    /// Only for one that isn't saved here: a saved one is in Open now then.
    let isOpen: Bool
    /// Whether End Project is offered: the server has just answered, and nobody is ending it.
    let mayEnd: Bool
    private let row: RunningProjectRow

    var isEnding: Bool { row.isEnding }
    /// Made when it is drawn: the model asks for the rows many times.
    var detail: String { Self.detail(row) }
    var drawnColor: Color { ProjectAppearance.color(palette: color, customHex: customColorHex) }
    var systemName: String { ProjectAppearance.systemName(symbol: symbol, customName: customSymbolName) }

    /// `saved` is this Mac's own Project with that id, whose look counts.
    init(_ row: RunningProjectRow, on server: ProjectPickerServer, saved: Project?) {
        id = row.id
        name = saved?.name ?? row.name
        color = saved?.color ?? row.look.color
        customColorHex = saved == nil ? row.look.customColorHex : saved?.customColorHex
        symbol = saved?.symbol ?? row.look.symbol
        customSymbolName = saved == nil ? row.look.customSymbolName : saved?.customSymbolName
        self.server = server.name
        isSaved = saved != nil
        isOpen = server.openHere.contains(row.id)
        mayEnd = server.status == .answered && server.mayEnd && !row.isEnding
        self.row = row
    }

    static func detail(_ row: RunningProjectRow) -> String {
        if row.isEnding { return String(localized: "Ending\u{2026}", comment: "Open Project picker: a Project on a server that is just being ended") }
        let count = row.runningTerminals == 1
            ? String(localized: "1 terminal", comment: "Open Project picker: how many terminals of a Project run on its server")
            : String(localized: "\(row.runningTerminals) terminals", comment: "Open Project picker: how many terminals of a Project run on its server")
        var names: [String] = []
        for controller in row.controllers where !names.contains(controller.name) { names.append(controller.name) }
        guard !names.isEmpty else { return count }
        return String(localized: "\(count) \u{00B7} controlled from \(names.joined(separator: ", "))", comment: "Open Project picker: a running Project; the arguments are \"4 terminals\" and the names of the Macs that control some of them")
    }
}

/// One server's part of the picker, above the other Projects.
struct ProjectPickerRunSection: Equatable, Identifiable {
    let pin: String
    let server: String
    /// Nil when only the notice is shown.
    let heading: String?
    let runs: [ProjectPickerRun]
    var notice: String?
    var offersSignIn = false

    var id: String { pin }

    /// Nil when there is nothing to say. `mayMissSome`: something can run there
    /// that Batty doesn't know of.
    init?(_ server: ProjectPickerServer, runs: [ProjectPickerRun], mayMissSome: Bool) {
        guard !runs.isEmpty || mayMissSome else { return nil }
        (pin, self.server, self.runs) = (server.pin, server.name, runs)
        let running = String(localized: "Running on \(server.name)", comment: "Open Project picker: heading above the Projects that run on a server; the argument is its name")
        switch server.status {
        case .answered, .noRuns:
            guard !runs.isEmpty else { return nil }
            heading = running
        case .unknown:
            heading = runs.isEmpty ? nil : String(localized: "\(running) \u{00B7} can't reach it", comment: "Open Project picker: heading above the Projects that ran on a server when it last answered; the argument is \"Running on cameron\"")
            if runs.isEmpty {
                notice = String(localized: "Can't reach \(server.name), so Projects running there may be missing.", comment: "Open Project picker: the argument is a server's name")
            }
        case .signInRequired:
            heading = runs.isEmpty ? nil : running
            notice = String(localized: "Sign in to \(server.name) to see what runs there.", comment: "Open Project picker: the argument is a server's name")
            offersSignIn = true
        }
    }
}
