// RunRestoreCheck.swift

import BelfryProtocol
import Foundation

/// What became of the running Project that a Session shows, after a relaunch or
/// a time without its server. Compares what the Session knows with what the
/// server says. No result starts, ends or types anything, or takes control.
nonisolated struct RunRestoreCheck: Sendable, Equatable {
    /// The Project's run on the server.
    struct Found: Sendable, Equatable {
        var id: String
        var state: RunState
        /// Nil when only the list of runs was asked for.
        var slots: [RunSlot]?
    }

    /// What this Mac may do on the server.
    struct Rights: Sendable, Equatable {
        var keyHash: String
        var permissions: RemoteDevicePermissions

        func mayControl(_ terminal: TerminalInfo) -> Bool {
            mayControl(createdBy: terminal.creator, onlyItsCreator: terminal.controllerPolicy.restrictsControlToCreator)
        }

        /// As Belfry decides it, for taking control and for ending.
        func mayControl(createdBy creator: TerminalCreator?, onlyItsCreator: Bool) -> Bool {
            guard permissions.contains(.controlOwn) else { return false }
            if case .device(_, keyHash) = creator { return true }
            return permissions.contains(.controlOthers) && !onlyItsCreator
        }
    }

    /// Lowercase, as in the labels.
    var projectID: String
    /// The run that the Session showed; nil when it knows none.
    var runID: String?
    /// The terminals of the Session's Tabs that can be the Project's.
    var shown: Set<String>
    /// Those with a Tab in any Window.
    var shownAnywhere: Set<String>
    /// The places of Tabs whose terminal isn't known yet.
    var pendingSlots: Set<String> = []
    /// What the user closed: terminals, and places whose terminal wasn't known.
    /// Nil when that isn't known. Then nothing is new.
    var closed: Set<String>?
    /// The server's list.
    var terminals: [TerminalInfo]
    /// The list is from after `found`.
    var isListFresh = false
    /// Nil when the server names no run of the Project.
    var found: Found?
    /// Nil when the server didn't say.
    var rights: Rights?
    /// Terminals that the server didn't let join.
    var refused: Set<String> = []

    enum Result: Sendable, Equatable {
        /// Ask for the Project's run.
        case askRun
        /// Ask for the list again.
        case askTerminals
        /// Have the server add these terminals to the run.
        case join([String])
        /// It runs as `runID`: these slots need a Tab.
        case runs(runID: String, adding: [RunSlot])
        /// It isn't running, and nor is anything that the Session shows of it. `isLost`: the
        /// server says that it restarted while the Project ran.
        case over(startedAgain: Bool, isLost: Bool = false)
        /// The server has no run for terminals of the Session that still run.
        case noRun
        /// Nothing can be said now. Look again with the server's next answer.
        case later
        /// Nothing can be said, and asking again wouldn't change that.
        case unknown
    }

    var result: Result {
        guard let found else {
            guard runID != nil else { return .unknown }
            guard let rights else { return .later }
            // Another device sees only the runs with a terminal it may see.
            return rights.permissions.contains(.controlOwn) ? notRunning(startedAgain: false) : .unknown
        }
        switch found.state {
        case .ending, .unknown: return .later
        case .ended, .lost: return runID == nil ? .unknown : notRunning(startedAgain: false)
        case .running: break
        }
        if found.id == runID {
            if found.slots == nil, !hasNews(in: found) { return .runs(runID: found.id, adding: []) }
        }
        guard let slots = found.slots else { return .askRun }
        if found.id != runID {
            let members = Set(slots.compactMap(\.terminal))
            // Another Mac had the server take the old terminals into a new run.
            guard !members.isDisjoint(with: shown.union(runID == nil ? [] : closed ?? [])) else {
                guard runID != nil else { return .unknown }
                // They can be behind a place that this Mac may not see.
                return slots.allSatisfy(\.visible) ? notRunning(startedAgain: true) : .unknown
            }
        }
        let strays = strays(of: found)
        return strays.isEmpty ? .runs(runID: found.id, adding: new(in: slots)) : .join(strays)
    }

    private func notRunning(startedAgain: Bool) -> Result {
        guard terminals.contains(where: { shown.contains($0.id) && Self.mayRun($0) }) else {
            return .over(startedAgain: startedAgain, isLost: found?.state == .lost)
        }
        // It can have ended between the two answers.
        guard isListFresh else { return .askTerminals }
        return isBeingEnded ? .later : .noRun
    }

    /// Whether all that the Session shows and that still runs was in its run, and the server says
    /// that this one has ended, or has another one running. They are gone in a few seconds. A
    /// server that lost the run doesn't say that.
    private var isBeingEnded: Bool {
        guard let runID, let found, found.id == runID ? found.state == .ended : found.state == .running else { return false }
        return terminals.allSatisfy { terminal in
            !shown.contains(terminal.id) || !Self.mayRun(terminal) || terminal.labels[ProjectRuns.runLabel]?.lowercased() == runID.lowercased()
        }
    }

    private static func mayRun(_ terminal: TerminalInfo) -> Bool {
        if case .exited = terminal.state { false } else { true }
    }

    /// Whether the list has something that the run's slots have to be read for.
    private func hasNews(in found: Found) -> Bool {
        !strays(of: found).isEmpty || !newcomers(inRun: found.id).isEmpty
    }

    /// The running terminals that the list names as the run's and that have no Tab yet, for example
    /// one that another Mac added.
    func newcomers(inRun runID: String) -> Set<String> {
        Set(terminals.filter { terminal in
            terminal.state == .running && terminal.labels[ProjectRuns.runLabel] == runID && isProjects(terminal)
                && isNew(terminal.id, slot: terminal.labels[ProjectRuns.slotLabel])
        }.map(\.id))
    }

    private func new(in slots: [RunSlot]) -> [RunSlot] {
        var added: Set<String> = []
        return slots.filter { slot in
            guard slot.visible, slot.state == .running, let id = slot.terminal, isNew(id, slot: slot.slot) else { return false }
            return added.insert(id).inserted
        }
    }

    private func isNew(_ terminalID: String, slot: String?) -> Bool {
        guard let closed, !closed.contains(terminalID), !shownAnywhere.contains(terminalID) else { return false }
        return slot.map { !closed.contains($0) && !pendingSlots.contains($0) } ?? true
    }

    /// Running terminals of the Project outside its run, as an older Batty
    /// leaves them, by age. Not one that asked for this run itself: the server
    /// adds it, and doing that twice could give it two places. Not one that the
    /// user closed: the next Open takes it in. Not one that an earlier run left,
    /// which is being ended, unless a Tab of the Session shows it: then the
    /// server decides.
    private func strays(of found: Found) -> [String] {
        guard let closed, let rights else { return [] }
        let members = Set(found.slots?.compactMap(\.terminal) ?? [])
        return terminals.filter { terminal in
            terminal.state == .running && terminal.labels[ProjectRuns.runLabel] != found.id && isProjects(terminal)
                && (shown.contains(terminal.id) || !ProjectRuns.isOfAnotherRun(terminal, than: found.id))
                && !members.contains(terminal.id) && !closed.contains(terminal.id) && !refused.contains(terminal.id)
                && rights.mayControl(terminal)
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map(\.id)
    }

    /// A program can copy a label, so only a paired device's counts.
    private func isProjects(_ terminal: TerminalInfo) -> Bool {
        ProjectRuns.isLabelled(terminal.placementLabels, for: projectID)
    }
}
