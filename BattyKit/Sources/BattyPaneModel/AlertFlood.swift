// AlertFlood.swift

import Foundation
import HostProtocol

/// Batty's own limit for the notifications that it finds in a Tab's output.
/// libghostty lets one through each second and drops the rest, so "needs your
/// permission" right after "Done" was lost. Here the last one always arrives,
/// if need be a little later.
nonisolated struct AlertFlood {
    static let window: Duration = .seconds(5)
    /// How many go through within `window`.
    static let limit = 5

    /// When each of the last ones went through, the oldest first.
    private var passed: [Duration] = []
    private var last: (alert: TerminalAlert, at: Duration)?
    /// Too many came: the newest of them waits.
    private var held: TerminalAlert?

    /// When the held one may go.
    var due: Duration? {
        guard held != nil else { return nil }
        return passed.first.map { $0 + Self.window } ?? .zero
    }

    /// True when `alert` goes through now. The same text again within `window`
    /// counts once, as in libghostty.
    mutating func passes(_ alert: TerminalAlert, at now: Duration) -> Bool {
        passed.removeAll { now - $0 >= Self.window }
        if held == nil {
            if let last, last.alert == alert, now - last.at < Self.window { return false }
            if passed.count < Self.limit {
                pass(alert, at: now)
                return true
            }
        }
        held = alert
        return false
    }

    /// The held one, once it is due.
    mutating func release(at now: Duration) -> TerminalAlert? {
        guard let held, let due, due <= now else { return nil }
        self.held = nil
        passed.removeAll { now - $0 >= Self.window }
        pass(held, at: now)
        return held
    }

    private mutating func pass(_ alert: TerminalAlert, at now: Duration) {
        passed.append(now)
        last = (alert, now)
    }
}
