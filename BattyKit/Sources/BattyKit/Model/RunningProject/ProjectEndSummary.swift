// ProjectEndSummary.swift

import BelfryProtocol
import Foundation

/// What an End of a running Project would do, and the words of the question before it. Made from
/// one look at the server, so that what is shown and what is confirmed are the same.
nonisolated struct ProjectEndSummary: Sendable, Equatable {
    enum Activity: Sendable, Equatable {
        case idle
        /// The program's title, if it says more than the terminal's name.
        case running(String?)
        /// The server names no foreground process.
        case unknown
    }

    /// A terminal that would end.
    struct Row: Identifiable, Sendable, Equatable {
        /// The terminal's.
        var id: String
        /// Nil for one that has the run's label and no place in it. The server ends those too.
        var slot: String?
        var name: String
        var isAgent = false
        /// Another client that controls it.
        var controller: String?
        /// Besides this app.
        var otherViewers = 0
        var activity = Activity.idle
    }

    /// A terminal that runs, and that this Mac may not end.
    struct Staying: Sendable, Equatable {
        var terminal: String
        var slot: String?
        var name: String
    }

    /// What this app has open on the server.
    struct Own: Sendable, Equatable {
        /// The terminals that a Tab here controls.
        var controlled: Set<String> = []
        /// Terminal → the Tabs here that watch it.
        var watching: [String: Int] = [:]
    }

    var project: String
    var server: String
    var runID: String
    var revision: UInt64
    var rows: [Row]
    var staying: [Staying]
    /// Those that run and that this Mac may not see.
    var hidden: Int
    /// The Session's terminal Tabs that stay. Nil without a Session.
    var otherTabs: Int?
    /// The Tabs that close and that were added to the run. No Update here saved them, but one on
    /// another Mac may have. None without a Session here, or
    /// for a Project that isn't saved on this Mac.
    var unsavedTabs = 0
    /// The Panes or Tabs of the Session here were changed since the Project started, and aren't those
    /// of the saved one.
    var isRearranged = false

    var ids: Set<String> { Set(rows.map(\.id)) }

    /// `notJoined`: terminals of the Project that the server didn't let into the run. It ends none of them.
    static func make(run: RunStatus, terminals: [TerminalInfo], notJoined: [String] = [], rights: RunRestoreCheck.Rights, own: Own = Own(),
                     project: String, server: String) -> ProjectEndSummary {
        let infos = Dictionary(terminals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [Row] = []
        var staying: [Staying] = []
        for (index, slot) in run.slots.enumerated() where slot.visible && slot.state == .running {
            guard let id = slot.terminal else { continue }
            let info = infos[id]
            if case .exited = info?.state { continue }
            let name = name(info, slot.title) ?? unnamed(index + 1)
            // One that this version can't read is shown all the same: the server would end it.
            guard info.map(rights.mayControl) ?? rights.mayControl(createdBy: slot.creator, onlyItsCreator: false) else {
                staying.append(Staying(terminal: id, slot: slot.slot, name: name))
                continue
            }
            rows.append(row(id, slot: slot.slot, name: name, info: info, controller: info?.controller ?? slot.controller, own: own))
        }
        let known = Set(run.slots.compactMap(\.terminal))
        for info in terminals where info.state == .running && !known.contains(info.id) {
            let position = run.slots.count + rows.count(where: { $0.slot == nil }) + staying.count(where: { $0.slot == nil }) + 1
            if info.labels[ProjectRuns.runLabel] == run.id, rights.mayControl(info) {
                rows.append(row(info.id, slot: nil, name: name(info, nil) ?? unnamed(position), info: info, controller: info.controller, own: own))
            } else if notJoined.contains(info.id) {
                staying.append(Staying(terminal: info.id, slot: nil, name: name(info, nil) ?? unnamed(position)))
            }
        }
        let ordered = rows.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)
        return ProjectEndSummary(project: project, server: server, runID: run.id, revision: run.membersRevision, rows: ordered, staying: staying,
                                 hidden: run.slots.count { !$0.visible && $0.state == .running })
    }

    private static func row(_ id: String, slot: String?, name: String, info: TerminalInfo?, controller: String?, own: Own) -> Row {
        var other: String?
        if let controller, !own.controlled.contains(id) {
            other = RunText.client(controller)
        }
        return Row(id: id, slot: slot, name: name, isAgent: info.map(RemoteTerminalGroups.isAgent) ?? false, controller: other,
                   otherViewers: max(0, (info?.observerCount ?? 0) - own.watching[id, default: 0]), activity: activity(of: info, named: name))
    }

    private static func activity(of info: TerminalInfo?, named name: String) -> Activity {
        guard let info, let shell = info.pid, let front = info.foregroundPid else { return .unknown }
        guard shell != front else { return .idle }
        return .running(RunText.title(info.title).flatMap { $0 == name ? nil : $0 })
    }

    private static func name(_ info: TerminalInfo?, _ title: String?) -> String? {
        RunText.title(info?.labels[RemoteAgentLabels.nameKey]) ?? RunText.title(title) ?? RunText.title(info?.description) ?? RunText.title(info?.title)
    }

    static func unnamed(_ position: Int) -> String {
        String(localized: "Terminal \(position)", comment: "A terminal of a running Project that has no name; the argument is its place, from 1")
    }
}

// MARK: - The question

/// Why the question is asked.
nonisolated enum ProjectEndReason: Sendable, Equatable {
    case asked
    /// The Project isn't what the user confirmed any more.
    case changed
    /// The End had no answer, and these still run.
    case unanswered
}

nonisolated extension ProjectEndSummary.Row {
    /// Agents, then what another client uses, then what is running or may be.
    fileprivate var order: Int {
        if isAgent { return 0 }
        if controller != nil || otherViewers > 0 { return 1 }
        return activity == .idle ? 3 : 2
    }

    /// Nothing is known that would be lost. What can't be told isn't idle.
    var isIdle: Bool { order == 3 }

    /// Nil when nothing is known that would be lost.
    var detail: String? {
        var parts: [String] = []
        if isAgent { parts.append(String(localized: "An agent is working in it", comment: "End Project?: beside a terminal")) }
        if let controller { parts.append(String(localized: "Controlled from \(controller)", comment: "End Project?: beside a terminal; the argument is a Mac's name")) }
        if otherViewers == 1 { parts.append(String(localized: "1 other viewer", comment: "End Project?: beside a terminal")) }
        if otherViewers > 1 { parts.append(String(localized: "\(otherViewers) other viewers", comment: "End Project?: beside a terminal")) }
        switch activity {
        case .idle: break
        case .running(nil): parts.append(String(localized: "Something is running", comment: "End Project?: beside a terminal"))
        case .running(let title?): parts.append(String(localized: "Something is running: \(title)", comment: "End Project?: beside a terminal; the argument is a program's title"))
        case .unknown: parts.append(String(localized: "Can't tell whether something is running", comment: "End Project?: beside a terminal"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }
}

nonisolated extension ProjectEndSummary {
    /// An End takes something with it that somebody may still need.
    var isInUse: Bool { !rows.allSatisfy(\.isIdle) }

    /// Whether an End takes nothing that wasn't in `listed`, or wasn't in use there. The question
    /// is new each time, but a program may go by an old list, so programs and viewers count here
    /// too. A program's title changes too often to count.
    func isAsListed(_ listed: ProjectEndSummary) -> Bool {
        ProjectRunEndState.isCovered(self, by: listed) && rows.allSatisfy { row in
            guard let then = listed.rows.first(where: { $0.id == row.id }) else { return false }
            return (row.activity == .idle || then.activity != .idle) && (row.otherViewers == 0 || then.otherViewers > 0)
        }
    }

    var title: String {
        String(localized: "End \u{201C}\(project)\u{201D} on \(server)?", comment: "The arguments are a Project's and a server's name")
    }

    var message: String {
        rows.count == 1
            ? String(localized: "1 terminal ends, with everything that runs in it.")
            : String(localized: "\(rows.count) terminals end, with everything that runs in them.")
    }

    func note(_ reason: ProjectEndReason) -> String? {
        switch reason {
        case .asked: nil
        case .changed: String(localized: "This Project changed.", comment: "End Project? is asked again, since its terminals aren't the ones that were shown")
        case .unanswered: String(localized: "\(server) didn't answer. These still run.", comment: "End Project? is asked again; the argument is a server's name")
        }
    }

    /// What stays, one sentence each.
    var remarks: [String] {
        var lines: [String] = []
        let names = staying.map(\.name).formatted(.list(type: .and, width: .narrow))
        if staying.count == 1 {
            lines.append(String(localized: "1 terminal keeps running, since \(server) doesn't let this Mac end it: \(names).", comment: "The arguments are a server's and a terminal's name"))
        } else if staying.count > 1 {
            lines.append(String(localized: "\(staying.count) terminals keep running, since \(server) doesn't let this Mac end them: \(names).",
                                comment: "The arguments are a number, a server's name and a list of terminals' names"))
        }
        if hidden == 1 { lines.append(String(localized: "1 terminal keeps running, since this Mac may not see it.")) }
        if hidden > 1 { lines.append(String(localized: "\(hidden) terminals keep running, since this Mac may not see them.")) }
        if otherTabs == 1 { lines.append(String(localized: "The Session stays open with its other Tab.")) }
        if let otherTabs, otherTabs > 1 { lines.append(String(localized: "The Session stays open with its \(otherTabs) other Tabs.")) }
        return lines
    }

    var unsavedRemark: String? {
        switch unsavedTabs {
        case 0: isRearranged ? String(localized: "Its Panes or Tabs were changed since it started, and may not be saved in it.", comment: "End Project?: beside the button Update Project…") : nil
        case 1: String(localized: "1 Tab was added since the Project started, and may not be saved in it.", comment: "End Project?: beside the button Update Project…")
        default: String(localized: "\(unsavedTabs) Tabs were added since the Project started, and may not be saved in it.", comment: "End Project?: beside the button Update Project…")
        }
    }

    var confirmTitle: String {
        rows.count == 1 ? String(localized: "End 1 Terminal") : String(localized: "End \(rows.count) Terminals")
    }
}
