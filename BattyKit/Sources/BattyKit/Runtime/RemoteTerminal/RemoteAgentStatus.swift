// RemoteAgentStatus.swift

import BelfryProtocol
import Foundation

/// What a named agent's hooks last posted with `belfry status` (docs/agent-status.md).
/// Belfry stores it unread, and any program in the terminal can post it: it is
/// shown as one of these two words, and never as text of the program's.
nonisolated enum RemoteAgentStatus: Equatable {
    /// It works on a turn.
    case busy
    /// It waits for its next instruction. `finishedAt`: when its last turn ended, if it says so.
    case idle(finishedAt: Date?)

    /// As in the posted body and in `batty remote list --json`.
    var word: String {
        switch self {
        case .busy: "busy"
        case .idle: "idle"
        }
    }

    static let schema = "batty.agent/1"
    static let maximumBodyBytes = 1024
    /// An agent that works prints; one that crashed or hangs doesn't.
    static let busyWithoutOutput: TimeInterval = 10 * 60
    /// Its hooks say busy again after each tool. Without that, output alone
    /// (a shell that is left after a crash) doesn't keep it busy.
    static let busyWithoutWord: TimeInterval = 60 * 60
    /// How far a post's time may be outside of what the terminal has lived.
    static let tolerance: TimeInterval = 60

    private struct Body: Decodable {
        var state: String
        var at: String?
    }

    /// Nil when nothing may be claimed: no status, one that isn't exactly
    /// `schema`, a busy that nothing backs any more, an ended terminal, or one
    /// that asks for the user.
    ///
    /// The post's time and the terminal's come from the server's clock, so they
    /// are only compared with each other. `now` is this Mac's: with a clock that
    /// is wrong by more than `busyWithoutOutput`, either way, a busy isn't claimed.
    static func of(_ terminal: TerminalInfo, now: Date) -> RemoteAgentStatus? {
        guard terminal.state == .running, terminal.attention.level == .none,
              let status = terminal.status, status.schema == schema, status.body.utf8.count <= maximumBodyBytes,
              let body = try? JSONDecoder().decode(Body.self, from: Data(status.body.utf8)) else { return nil }
        let lastOutput = terminal.lastOutputAt ?? terminal.createdAt
        var posted: Date?
        if let at = body.at {
            guard let date = date(at), date >= terminal.createdAt - tolerance, date <= lastOutput + busyWithoutOutput else { return nil }
            posted = date
        }
        switch body.state {
        case "busy":
            guard let posted, lastOutput.timeIntervalSince(posted) <= busyWithoutWord,
                  abs(now.timeIntervalSince(lastOutput)) < busyWithoutOutput else { return nil }
            return .busy
        case "idle":
            return .idle(finishedAt: posted)
        default:
            return nil
        }
    }

    /// Only "2026-12-25T18:04:05Z", which `date -u` can write.
    private static func date(_ text: String) -> Date? {
        guard let date = try? Date(text, strategy: .iso8601), date.formatted(.iso8601) == text else { return nil }
        return date
    }
}
