// RemoteShowing.swift

import BelfryProtocol
import Foundation

/// The first showing of a Tab that listened: its own stream goes on, and what
/// it brings waits here, while a second stream fetches what the terminal
/// printed before. Both count the same output, so they are joined where the
/// second one's replay ends.
nonisolated struct RemoteShowing {
    /// More than this waiting, and the Tab draws everything on a new stream.
    static let waitingLimit = 4 * RemoteTerminalBridge.backpressureChunk

    /// The two streams as one.
    struct Join: Equatable {
        /// Everything up to `end`, as the second stream sent it.
        var replay: Data
        var position: ReplayPosition
        /// The part of `replay` that nobody has read for alerts.
        var unheard: Data
        /// What the Tab's own stream already brought from the end of `replay` on.
        var after: Data
        /// Bytes that stream still has to bring which `replay` has.
        var overlap: UInt64
    }

    /// Tells this showing's events from an earlier one's.
    let id: Int
    /// The offset of the first byte that waits.
    let start: UInt64
    private(set) var waiting = Data()
    var history: (any RemoteStreamHandle)?
    private var position: ReplayPosition?
    private var replay = Data()

    init(id: Int, start: UInt64) {
        self.id = id
        self.start = start
    }

    /// False once too much waits.
    mutating func wait(_ output: Data) -> Bool {
        waiting.append(output)
        return waiting.count <= Self.waitingLimit
    }

    mutating func startReplay(at position: ReplayPosition) {
        self.position = position
    }

    mutating func addReplay(_ data: Data) {
        replay.append(data)
    }

    /// Nil when it isn't certain where the streams meet.
    func join() -> Join? {
        guard let position, position.start <= start, start <= position.end, position.end - position.start == UInt64(replay.count) else { return nil }
        let unheard = Data(replay.dropFirst(Int(start - position.start)))
        let shared = min(unheard.count, waiting.count)
        guard unheard.prefix(shared) == waiting.prefix(shared) else { return nil }
        return Join(replay: replay, position: position, unheard: unheard, after: Data(waiting.dropFirst(shared)), overlap: UInt64(unheard.count - shared))
    }
}
