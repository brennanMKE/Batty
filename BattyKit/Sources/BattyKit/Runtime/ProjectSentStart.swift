// ProjectSentStart.swift

import BelfryProtocol
import Foundation

/// A start that was sent to a server. A Belfry with `projects.runs.startOnce` answers the same one
/// again, by its `requestID`, with the first one's answer, and starts nothing. Never written to
/// disk: it has the Project's commands.
nonisolated struct ProjectSentStart: Sendable {
    /// Belfry counts `CreateRequestID.window` from its answer, so this long after the first sending
    /// one that is slow to arrive is still in time.
    static let limit = CreateRequestID.window - 120

    /// What `request` was made from.
    enum Source: Sendable {
        /// The saved Project, for the places of its Tabs.
        case project(ProjectRunDefinition, ProjectLayout)
        /// What the server keeps of a run that it lost.
        case lostRun(LostRun)
    }

    struct LostRun: Sendable, Equatable {
        var id: String
        var slots: [String]
        /// Of all that the run has, also when `runsCommands` is false.
        var commandsHash: String
        var runsCommands: Bool
        var needsPaste: Bool
    }

    let request: RunStartRequest
    let source: Source
    var start: ProjectRunOpenState.Start
    let sentAt: RemoteSentCreate.Moment

    /// False once the clock was set back.
    func isRemembered(at now: RemoteSentCreate.Moment) -> Bool { Self.isRemembered(sentAt, at: now) }

    static func isRemembered(_ sentAt: RemoteSentCreate.Moment, at now: RemoteSentCreate.Moment) -> Bool {
        now.seconds(since: sentAt).map { $0 < limit } ?? false
    }

    /// Whether `other` starts the same: the same Tabs, folders and commands in the same layout.
    /// Only the Tabs' ids differ, which are new for each start. Or the same run again, with the
    /// same commands.
    @MainActor
    func asksFor(_ other: Source) -> Bool {
        switch (source, other) {
        case (.project(let mine, let layout), .project(let other, let otherLayout)): Self.withoutIDs(mine) == Self.withoutIDs(other) && layout == otherLayout
        case (.lostRun(let mine), .lostRun(let other)): mine == other
        case (.project, .lostRun), (.lostRun, .project): false
        }
    }

    var definition: ProjectRunDefinition? { if case .project(let definition, _) = source { definition } else { nil } }
    var needsPaste: Bool {
        switch source {
        case .project(let definition, _): definition.needsPaste
        case .lostRun(let run): run.runsCommands && run.needsPaste
        }
    }

    private static func withoutIDs(_ definition: ProjectRunDefinition) -> ProjectRunDefinition {
        var definition = definition
        for index in definition.project.tabs.indices { definition.project.tabs[index].id = "\(index)" }
        for index in definition.origins.indices { definition.origins[index].slot = "\(index)" }
        return definition
    }
}

/// The starts whose answers didn't come, until Batty quits. One for each Project on each server.
final class ProjectSentStarts {
    private var starts: [ProjectRunKey: ProjectSentStart] = [:]

    var isEmpty: Bool { starts.isEmpty }
    var count: Int { starts.count }

    subscript(key: ProjectRunKey, at now: RemoteSentCreate.Moment) -> ProjectSentStart? {
        guard let sent = starts[key] else { return nil }
        guard sent.isRemembered(at: now) else {
            starts[key] = nil
            return nil
        }
        return sent
    }

    /// Lets go of every start that is too old to be sent again, with its commands.
    func note(_ sent: ProjectSentStart, for key: ProjectRunKey, at now: RemoteSentCreate.Moment) {
        starts = starts.filter { $0.value.isRemembered(at: now) }
        starts[key] = sent
    }

    /// Its outcome is known. A later one stays.
    func forget(_ sent: ProjectSentStart, for key: ProjectRunKey) {
        if starts[key]?.request.requestID == sent.request.requestID { starts[key] = nil }
    }

    /// It runs, so the start that made it is known.
    func saw(_ running: ProjectRunning, for key: ProjectRunKey) {
        guard let sent = starts[key], sent.start.isSeen(in: running) else { return }
        starts[key] = nil
    }
}
