// RemoteInputLoss.swift

import Foundation

/// What a remote Tab knows about typing that may not have arrived, until it
/// has said so.
nonisolated enum RemoteInputLoss: Sendable, Equatable {
    case none
    /// Sent on one stream that dropped before the last answer. The server may
    /// know that all of it arrived, up to the number `last`.
    case unanswered(last: UInt64)
    /// Some never went out, or no answer can tell about all of it.
    case certain

    /// A stream dropped without an answer for `last`. A number that arrived on
    /// one stream proves nothing about an earlier one, so two losses stay a loss.
    mutating func add(last: UInt64, isProvable: Bool) {
        self = self == .none && isProvable ? .unanswered(last: last) : .certain
    }
}
