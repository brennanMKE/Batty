// RemoteTerminalDrops.swift

import Foundation

/// Which Disconnected terminals are certain enough to color the Remote
/// Terminals icon: two answers from their server, at least
/// `confirmation` apart, with none in between that said otherwise. Times are
/// seconds on whatever clock the caller uses; it must not run during sleep.
nonisolated struct RemoteTerminalDrops: Sendable, Equatable {
    static let confirmation: TimeInterval = 30

    private struct Drop: Sendable, Equatable {
        var since: TimeInterval
        var isSure: Bool
    }

    /// Pin → terminal id.
    private var drops: [String: [String: Drop]] = [:]

    /// An answer from `pin`: the ids it lists as Disconnected, or nil when it
    /// didn't answer.
    mutating func note(pin: String, disconnected: Set<String>?, at time: TimeInterval) {
        let known = drops[pin] ?? [:]
        var next: [String: Drop] = [:]
        for id in disconnected ?? [] {
            let since = known[id]?.since ?? time
            next[id] = Drop(since: since, isSure: time - since >= Self.confirmation)
        }
        drops[pin] = next.isEmpty ? nil : next
    }

    /// A Tab here shows it again.
    mutating func remove(pin: String, terminalID: String) {
        drops[pin]?[terminalID] = nil
        if drops[pin]?.isEmpty == true { drops[pin] = nil }
    }

    mutating func keepOnly(pins: Set<String>) {
        drops = drops.filter { pins.contains($0.key) }
    }

    /// Pin → the terminals that count.
    var sure: [String: Set<String>] {
        drops.compactMapValues { terminals in
            let ids = Set(terminals.filter(\.value.isSure).keys)
            return ids.isEmpty ? nil : ids
        }
    }

    /// How long after `time` to ask `pin` again, so its longest-waiting
    /// terminal can count; nil when none is waiting.
    func askAgain(pin: String, at time: TimeInterval) -> TimeInterval? {
        drops[pin]?.values.filter { !$0.isSure }.map(\.since).min().map { max(0, $0 + Self.confirmation - time) }
    }
}
