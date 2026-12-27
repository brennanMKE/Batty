// RunArrangementSender.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RunArrangementSender")

/// What this Mac's user changed between two looks at a Session.
nonisolated struct RunArrangementChange: Codable, Sendable, Equatable {
    var from: ShownArrangement
    var to: ShownArrangement

    /// The neighbors then have its room, which would hide another change of their sizes.
    var closesAPane: Bool { !Set(from.paneIDs).isSubset(of: to.paneIDs) }
}

/// What this Mac may do with the arrangement of one running Project, as far as it knows.
nonisolated struct RunArrangementRights: Sendable, Equatable {
    /// The server is paired and Remote Terminals is on.
    var isPaired = true
    /// Nil when the server didn't say.
    var permissions: RemoteDevicePermissions?
    /// The running terminals of it that this Mac may control. Nil when none is listed.
    var controllable: Set<String>?

    var mayWrite: Bool { mayWriteAny && controllable?.isEmpty != true }
    /// Of any Project on that server.
    var mayWriteAny: Bool { permissions?.contains(.controlOwn) != false }
}

/// Writes what this Mac's user changed in the Panes and Tabs of running Projects to their servers.
/// It knows no Session, so a write goes on when one closes. It can only read a run and write its
/// arrangement: nothing here starts, ends or types anything.
///
/// Only changes are sent. Each is applied to the arrangement that was just read and written with the
/// revision of that one. Nothing of it is ever shown: the terminals aren't concerned.
@MainActor
final class RunArrangementSender {
    typealias Ask = @MainActor (GatewayCall) async -> Result<GatewayReply, GatewayCallError>

    /// How often one is refused, because another Mac wrote in between, before it waits.
    static let mostConflicts = 3
    /// While a server is away for long. More are joined, which can hide a size that was changed.
    static let mostSteps = 32

    /// A write that may have arrived.
    private struct Sent {
        var put: RunArrangementPut
        var after: RunArrangementMerge.Memory
    }

    private final class Lane {
        let run: SessionRun
        /// Oldest first. The first `inWork` of them are in the write that is being made.
        var changes: [RunArrangementChange] = []
        var inWork = 0
        /// Goes out again as it was, before anything else.
        var unanswered: Sent?
        var memory = RunArrangementMerge.Memory()
        /// What this Mac was allowed when the server refused a write.
        var refused: RunArrangementRights?
        var task: Task<Void, Never>?
        /// What the layout file has of `changes`; made once for each change.
        var kept: (changes: [RunArrangementChange], text: String?)?

        init(run: SessionRun) { self.run = run }
    }

    private let ask: Ask
    private let rights: @MainActor (SessionRun) -> RunArrangementRights
    private let makeWriteID: @MainActor () -> String
    private var lanes: [SessionRun: Lane] = [:]

    init(ask: @escaping Ask, rights: @escaping @MainActor (SessionRun) -> RunArrangementRights, makeWriteID: @escaping @MainActor () -> String = { UUID().uuidString.lowercased() }) {
        self.ask = ask
        self.rights = rights
        self.makeWriteID = makeWriteID
    }

    /// Without the right to write, the change is this Mac's alone, also when it gets the right later.
    func add(_ change: RunArrangementChange, for run: SessionRun) {
        let lane = lanes[run] ?? makeLane(run)
        guard mayWrite(lane) else { return }
        let steps = lane.changes.count - lane.inWork
        if steps > 0, let last = lane.changes.last, last.to == change.from, steps >= Self.mostSteps || (!last.closesAPane && !change.closesAPane) {
            lane.changes[lane.changes.count - 1].to = change.to
        } else {
            lane.changes.append(change)
        }
        goOn(lane)
    }

    /// The changes that wait, oldest first.
    func waiting(for run: SessionRun) -> [RunArrangementChange] { lanes[run]?.changes ?? [] }

    /// What waited when Batty quit, oldest first. It goes out once the server answers, before what
    /// the user changes now. Two Sessions can have kept the same.
    func restore(_ changes: [RunArrangementChange], for run: SessionRun) {
        guard !changes.isEmpty, lanes[run] == nil else { return }
        makeLane(run).changes = changes
    }

    /// `waiting(for:)` for the layout file. Also what is being written: without an answer nobody
    /// knows whether it arrived, and to apply it twice changes nothing.
    func keptText(for run: SessionRun) -> String? {
        guard let lane = lanes[run], !lane.changes.isEmpty else { return nil }
        if let kept = lane.kept, kept.changes == lane.changes { return kept.text }
        let text = KeptArrangementChanges.text(lane.changes)
        if text == nil { logger.notice("arrangement: what waits for run \(run.runID, privacy: .public) is too large to be kept over a quit") }
        lane.kept = (lane.changes, text)
        return text
    }

    /// The server answers again, or said something new: what waits for it goes out.
    func serverAnswered(pin: String) {
        for lane in lanes.values where lane.run.pin == pin { goOn(lane) }
    }

    /// The write that is being made, for tests to await.
    func task(for run: SessionRun) -> Task<Void, Never>? { lanes[run]?.task }

    /// Whether something of the Project at `key` waits or is being written.
    func isBusy(_ key: ProjectRunKey) -> Bool { lanes(of: key).contains { !$0.changes.isEmpty || $0.task != nil } }

    /// Returns when everything of the Project at `key` is written, or can't be now.
    func settled(_ key: ProjectRunKey) async {
        for lane in lanes(of: key) {
            goOn(lane)
            await lane.task?.value
        }
    }

    /// Forgets what waits. A write that is on its way can still arrive.
    func drop(_ key: ProjectRunKey) {
        for lane in lanes(of: key) { lanes[lane.run] = nil }
    }

    func drop(_ run: SessionRun) { lanes[run] = nil }

    private func lanes(of key: ProjectRunKey) -> [Lane] {
        lanes.values.filter { $0.run.pin == key.pin && $0.run.projectID == key.projectID }
    }

    private func makeLane(_ run: SessionRun) -> Lane {
        // An earlier run with nothing to send is over.
        for old in lanes(of: ProjectRunKey(projectID: run.projectID, pin: run.pin)) where old.changes.isEmpty && old.task == nil { lanes[old.run] = nil }
        let lane = Lane(run: run)
        lanes[run] = lane
        return lane
    }

    private func mayWrite(_ lane: Lane) -> Bool {
        let rights = rights(lane.run)
        return rights.mayWrite && rights != lane.refused
    }

    // MARK: - One write after another

    private func goOn(_ lane: Lane) {
        guard lane.task == nil, !lane.changes.isEmpty else { return }
        lane.task = Task { await send(lane) }
    }

    private enum Next { case again, wait, over }

    private func send(_ lane: Lane) async {
        defer { lane.task = nil }
        var conflicts = 0
        while isKept(lane), !lane.changes.isEmpty, rights(lane.run).isPaired {
            // Each change was allowed when it was added. Which terminals this Mac may control isn't asked
            // again: with its Session closed, a list from before a new Tab would say none.
            guard rights(lane.run).mayWriteAny else { return forgetChanges(lane) }
            let next = await write(lane, conflicts: &conflicts)
            guard isKept(lane) else { return }
            if lane.unanswered == nil { lane.inWork = 0 }
            switch next {
            case .again: break
            case .wait: return
            case .over:
                logger.notice("arrangement: run \(lane.run.runID, privacy: .public) is over; nothing more is sent")
                lanes[lane.run] = nil
                return
            }
        }
    }

    private func isKept(_ lane: Lane) -> Bool { lanes[lane.run] === lane }

    private func write(_ lane: Lane, conflicts: inout Int) async -> Next {
        let target = GatewayServerTarget(pin: lane.run.pin), projectID = lane.run.projectID.uuidString.lowercased()
        // Also before a repeat: the call to write doesn't name the run.
        let run: RunStatus
        switch await ask(.run(target, projectID: projectID)) {
        case .success(.run(let status)): run = status
        case .success: return .wait
        case .failure(let error): return refusal(error, lane)
        }
        guard isKept(lane) else { return .over }
        guard run.id == lane.run.runID, ProjectRuns.normalizedID(run.projectId) == projectID else { return .over }
        switch run.state {
        case .running: break
        case .ended, .lost: return .over
        case .ending, .unknown: return .wait
        }

        let sent: Sent
        if let unanswered = lane.unanswered {
            sent = unanswered
        } else {
            lane.inWork = lane.changes.count
            let merge = await RunArrangementMerge.make(lane.changes, onto: run.arrangement, slots: Set(run.slots.map(\.slot)), memory: lane.memory)
            guard isKept(lane) else { return .over }
            switch merge.result {
            case .same:
                finish(lane, merge.memory)
                return .again
            case .unreadable:
                logger.notice("arrangement: the server has one that this version can't read; it stays")
                finish(lane, merge.memory)
                return .again
            case .tooLarge:
                logger.notice("arrangement: too large to write; the last one stays")
                finish(lane, merge.memory)
                return .again
            case .write(let text):
                sent = Sent(put: RunArrangementPut(arrangement: text, ifRevision: run.arrangementRevision, writeId: makeWriteID()), after: merge.memory)
            }
        }
        lane.unanswered = sent
        switch await ask(.runPutArrangement(target, projectID: projectID, sent.put)) {
        case .success(.runArrangement(let written)):
            // It was started again since it was read.
            guard written.run == lane.run.runID else { return .over }
            logger.notice("arrangement: written, revision \(written.arrangementRevision, privacy: .public)")
            conflicts = 0
            finish(lane, sent.after)
            return .again
        case .failure(.runRefused(let refusal)) where refusal.reason == RunRefusal.Reason.arrangement:
            lane.unanswered = nil
            conflicts += 1
            return conflicts < Self.mostConflicts ? .again : .wait
        case .success: return .wait
        case .failure(let error): return refusal(error, lane)
        }
    }

    private func refusal(_ error: GatewayCallError, _ lane: Lane) -> Next {
        if ProjectRunOpenState.meansNotFound(error) || error.meansNoRuns || error.meansRunEnded { return .over }
        if ProjectRunOpenState.meansNotPermitted(error) {
            lane.refused = rights(lane.run)
            logger.notice("arrangement: this Mac may not write it")
            forgetChanges(lane)
            return .wait
        }
        // The server has looked at it, and would refuse the same again.
        let isInvalid = switch error {
        case .runRefused(let refusal): refusal.code == BelfryErrorCode.invalidRequest || refusal.code == BelfryErrorCode.tooLarge
        case .belfry(.http(let status, _)): status == 400 || status == 413
        default: false
        }
        guard isInvalid, let sent = lane.unanswered else { return .wait }
        logger.notice("arrangement: refused as invalid; the last one stays")
        finish(lane, sent.after)
        return .again
    }

    private func finish(_ lane: Lane, _ memory: RunArrangementMerge.Memory) {
        lane.changes.removeFirst(lane.inWork)
        (lane.inWork, lane.unanswered, lane.memory) = (0, nil, memory)
    }

    private func forgetChanges(_ lane: Lane) {
        (lane.changes, lane.inWork, lane.unanswered) = ([], 0, nil)
    }
}

/// The server's arrangement with one change after another applied to it.
nonisolated struct RunArrangementMerge: Sendable, Equatable {
    enum Result: Sendable, Equatable {
        case same
        case write(String)
        /// A newer version's, or a damaged one.
        case unreadable
        /// `RunArrangement.encoded()` refuses it.
        case tooLarge
    }

    /// What the changes so far left open. A Tab without a place isn't in it: the merge gives it one
    /// with the next write.
    struct Memory: Sendable, Equatable {
        /// By slot, the name before a new one that no write has taken along. Nil for none.
        var names: [String: String?] = [:]
    }

    var result: Result
    var memory: Memory

    /// Off the main actor: with many Panes it takes a while.
    @concurrent
    static func make(_ changes: [RunArrangementChange], onto text: String?, slots: Set<String>, memory: Memory) async -> RunArrangementMerge {
        var memory = memory
        // Nobody has written one.
        let empty = RunArrangement(root: .terminals(.init(slots: [])), saved: [:])
        guard let theirs = text.map(RunArrangement.init(decoding:)) ?? empty else { return RunArrangementMerge(result: .unreadable, memory: memory) }
        var arrangement = theirs
        for change in changes {
            var from = change.from
            let shown = Set(change.to.slots)
            for slot in shown where memory.names[slot] == nil && from.titles[slot] != change.to.titles[slot] {
                memory.names.updateValue(from.titles[slot], forKey: slot)
            }
            for (slot, name) in memory.names { from.titles[slot] = name }
            let next = arrangement.applying(from: from, to: change.to, keeping: slots)
            guard next != arrangement else { continue }
            memory.names = memory.names.filter { !shown.contains($0.key) || !slots.contains($0.key) }
            arrangement = next
        }
        guard arrangement != theirs else { return RunArrangementMerge(result: .same, memory: memory) }
        return RunArrangementMerge(result: arrangement.encoded().map(Result.write) ?? .tooLarge, memory: memory)
    }
}

nonisolated extension ShownArrangement {
    var paneIDs: [UUID] { root?.leaves.map(\.id) ?? [] }

    var slots: [String] {
        root?.leaves.flatMap { if case .terminals(let slots) = $0.content { slots } else { [String]() } } ?? []
    }
}
