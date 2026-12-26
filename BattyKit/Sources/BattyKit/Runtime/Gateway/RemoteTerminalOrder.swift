// RemoteTerminalOrder.swift

import BelfryProtocol
import Foundation

/// The order of a server's rows: running before ended, newest activity first
/// within each, as of the last look. Between two looks a terminal keeps its
/// place whatever it prints, so rows don't move under the pointer.
nonisolated struct RemoteTerminalOrder: Sendable, Equatable {
    /// Seconds between two looks, for lists that nobody asked for.
    static let pace: TimeInterval = 15

    /// Terminal id → its activity at the last look, or when it was first listed.
    private var activity: [String: Date] = [:]

    mutating func note(_ terminals: [TerminalInfo], looksAgain: Bool) {
        let known = looksAgain ? [:] : activity
        activity = Dictionary(terminals.map { ($0.id, known[$0.id] ?? Self.activity(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    func sorted(_ terminals: [TerminalInfo]) -> [TerminalInfo] {
        terminals.sorted { a, b in
            let aRunning = a.state == .running, bRunning = b.state == .running
            if aRunning != bRunning { return aRunning }
            return (activity[a.id] ?? Self.activity(of: a)) > (activity[b.id] ?? Self.activity(of: b))
        }
    }

    private static func activity(of terminal: TerminalInfo) -> Date { terminal.lastOutputAt ?? terminal.createdAt }
}
