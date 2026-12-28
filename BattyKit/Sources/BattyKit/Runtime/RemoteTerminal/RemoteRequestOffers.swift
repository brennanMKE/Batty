// RemoteRequestOffers.swift

import BattyChannelCore
import Foundation

enum RemoteRequestOutcome {
    case ok(ChannelJSON?, message: String?), declined
    /// Why, in Batty's words, for the program.
    case failed(String?)
}

/// What the program is told. Each request gets at most one. `waiting` isn't here: the bridge sends
/// it, and this can come too late then.
enum RemoteRequestReply {
    case outcome(RemoteRequestOutcome), busy, off
}

/// The requests of one remote Tab's programs to show terminals, while the server is asked about
/// them. Nothing asks the user.
@MainActor
final class RemoteRequestOffers {
    /// As many as Belfry passes on for a terminal at once.
    static let splitLimit = 4

    private struct Split {
        let answer: @MainActor (RemoteRequestReply) -> Void
        var lookup: RemoteTerminalLookup?
    }

    private var splits: [UUID: Split] = [:]
    let clock: any SchedulingClock
    /// The last one started; tests await it.
    var latestLookup: RemoteTerminalLookup?

    init(clock: any SchedulingClock) {
        self.clock = clock
    }

    /// Starts looking up a request to show terminals, or returns false when there are too many.
    /// Whatever ends the request ends the lookup.
    func beginSplit(_ requestID: UUID, answer: @escaping @MainActor (RemoteRequestReply) -> Void, lookUp: () -> RemoteTerminalLookup) -> Bool {
        guard splits.count < Self.splitLimit, splits[requestID] == nil else { return false }
        splits[requestID] = Split(answer: answer, lookup: lookUp())
        return true
    }

    func isLookingUp(_ requestID: UUID) -> Bool { splits[requestID] != nil }

    /// Asks the server once more for the same request, unless that ended.
    func lookUpAgain(_ requestID: UUID, lookUp: () -> RemoteTerminalLookup) {
        guard splits[requestID] != nil else { return }
        splits[requestID]?.lookup = lookUp()
    }

    /// False when the request ended meanwhile, so that nothing may happen for it.
    func endSplit(_ requestID: UUID) -> Bool { splits.removeValue(forKey: requestID) != nil }

    private func dropSplits(reply: RemoteRequestReply? = nil) {
        let dropped = splits.values
        splits = [:]
        for split in dropped {
            split.lookup?.cancel()
            if let reply { split.answer(reply) }
        }
    }

    /// Nobody can be answered any more.
    func withdraw() {
        dropSplits()
    }

    /// The request was withdrawn, by whomever.
    func cancel(requestID: UUID) {
        splits.removeValue(forKey: requestID)?.lookup?.cancel()
    }

    /// The server's setting became Never.
    func turnOff() {
        dropSplits(reply: .off)
    }
}
