// RemoteTypedLines.swift

import Foundation

/// Whether the server's terminal may have the beginning of a line after typing
/// was lost, or the user believes that it has. A value type; the bridge feeds it.
nonisolated struct RemoteTypedLines: Sendable, Equatable {
    /// A server that never answers must not make this grow.
    static let limit = 1024

    private struct Unanswered: Equatable {
        var seq: UInt64
        /// The line's state once it has arrived.
        var isUnfinished: Bool
    }

    /// All the user typed, whether or not it was sent.
    private var typed = TypedLine()
    /// At the last answer.
    private var wasUnfinished = false
    private var unanswered: [Unanswered] = []

    var mayBeMidLine: Bool {
        wasUnfinished || typed.isUnfinished || unanswered.contains(where: \.isUnfinished)
    }

    mutating func sent(_ data: Data, seq: UInt64) {
        typed.feed(data)
        unanswered.append(Unanswered(seq: seq, isUnfinished: typed.isUnfinished))
        guard unanswered.count > Self.limit else { return }
        let old = unanswered.prefix(Self.limit / 2)
        wasUnfinished = wasUnfinished || old.contains(where: \.isUnfinished)
        unanswered.removeFirst(old.count)
    }

    /// It never went to the server.
    mutating func dropped(_ data: Data) {
        typed.feed(data)
    }

    mutating func answered(_ seq: UInt64) {
        guard let last = unanswered.last(where: { $0.seq <= seq }) else { return }
        wasUnfinished = last.isUnfinished
        unanswered.removeAll { $0.seq <= seq }
    }

    /// No more answers come for what was sent.
    mutating func settle() {
        wasUnfinished = wasUnfinished || unanswered.contains(where: \.isUnfinished)
        unanswered = []
    }

    /// The user was told. A line that may be open stays so until one that
    /// ends arrives; the server has closed a paste that was cut.
    mutating func reported() {
        settle()
        typed = TypedLine(isUnfinished: typed.isUnfinished)
    }
}
