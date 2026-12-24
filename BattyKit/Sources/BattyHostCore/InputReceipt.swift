// InputReceipt.swift

import Foundation
import HostProtocol

/// How much of one client's input stream a Terminal Session has received. The
/// client sends the rest after a lost connection, so a count that isn't
/// certain is nil: 0 would make it send everything twice.
nonisolated struct InputReceipt: Equatable, Sendable {
    private(set) var stream: UUID?
    private(set) var count: UInt64?

    init(stream: UUID? = nil, count: UInt64? = nil) {
        self.stream = stream
        self.count = stream == nil ? nil : count
    }

    /// For a shell that is only being started: nothing can have reached it.
    init(startingWith stream: HostInputStream?) {
        self.init(stream: stream?.id, count: 0)
    }

    /// What the helper answers to a client that opens the Terminal Session
    /// with `requested`.
    mutating func open(_ requested: HostInputStream?) -> UInt64? {
        if let requested, requested.isNew {
            self = InputReceipt(startingWith: requested)
        } else if requested?.id != stream {
            // An older client, or a stream this Terminal Session has never
            // had or no longer has: what arrived of it isn't known.
            self = InputReceipt(stream: requested?.id)
        }
        return count
    }

    /// Input that was refused counts too: the user is told of that, and it
    /// must not come again.
    mutating func received(_ bytes: Int) {
        if let count { self.count = count + UInt64(bytes) }
    }
}
