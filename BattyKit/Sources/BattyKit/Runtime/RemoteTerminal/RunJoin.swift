// RunJoin.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RunJoin")

/// The running Project that a create asks the server to add its terminal to.
/// The server refuses the create once that run has ended.
nonisolated struct RunJoin: Sendable, Equatable {
    /// How long the server has to add a terminal by itself. One that is added
    /// twice at a time would get two places.
    static let grace: Duration = .seconds(3)

    var projectID: String
    var runID: String

    /// Nil when `labels` name no run.
    init?(labels: [String: String]) {
        guard let run = labels[ProjectRuns.runLabel], let project = labels[ProjectSlotRequest.projectLabel] else { return nil }
        (projectID, runID) = (project, run)
    }

    /// `batty.project` lets an older Batty find the terminal, and lets it join
    /// later if it can't now. `slot` is new for each terminal.
    static func labels(_ run: SessionRun, slot: String) -> [String: String] {
        [ProjectSlotRequest.projectLabel: run.projectID.uuidString.lowercased(), ProjectRuns.runLabel: run.runID, ProjectRuns.slotLabel: slot]
    }

    /// `error`, a refused create's, as the end of the run when that is why.
    /// The refusal itself reaches Batty only as text.
    func refusal(of error: GatewayCallError, on target: GatewayServerTarget, _ channel: any RemoteGatewayChannel) async -> GatewayCallError? {
        guard case .belfry(.http(409, let text)) = error else { return nil }
        let hasEnded: Bool
        do throws(GatewayCallError) {
            guard case .run(let run) = try await channel.call(.run(target, projectID: projectID)) else { return nil }
            hasEnded = run.id != runID || run.state != .running
        } catch {
            guard case .runRefused(let refusal) = error else { return nil }
            hasEnded = refusal.code == BelfryErrorCode.notFound
        }
        guard hasEnded else { return nil }
        return .runRefused(RunRefusal(error: text, code: BelfryErrorCode.conflict, reason: RunRefusal.Reason.notRunning))
    }

    /// For a terminal of this run whose create got no answer: the server may
    /// have failed to add it. If this fails too, the terminal joins when the
    /// Project is opened again.
    func addIfMissing(_ terminalID: String, on target: GatewayServerTarget, _ channel: any RemoteGatewayChannel, clock: any SchedulingClock) async {
        await clock.sleep(for: Self.grace)
        do throws(GatewayCallError) {
            guard case .run(let run) = try await channel.call(.run(target, projectID: projectID)),
                  run.id == runID, run.state == .running, !run.slots.contains(where: { $0.terminal == terminalID }) else { return }
            _ = try await channel.call(.runAddMembers(target, projectID: projectID, terminals: [terminalID]))
            logger.notice("added \(terminalID, privacy: .public) to its running Project")
        } catch {
            logger.notice("couldn't add \(terminalID, privacy: .public) to its running Project")
        }
    }
}
