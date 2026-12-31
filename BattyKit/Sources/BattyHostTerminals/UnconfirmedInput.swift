// UnconfirmedInput.swift

import Foundation
import HostProtocol
import BattyPaneModel
import BattyXPCCore
import BattyServe
import BattySystemSupport
import PTYShim
import BattyCLICore

/// One Terminal Session's input that the helper hasn't confirmed, kept so that
/// exactly the missing part can be sent after a lost connection. A value type
/// without I/O. Positions count the bytes of the input stream from its start.
nonisolated struct UnconfirmedInput: Sendable, Equatable {
    /// How much is kept. Past it the oldest is forgotten, and a loss then
    /// counts as one that can't be put right.
    static let defaultLimit = 32 * 1024 * 1024
    /// What one frame costs besides its bytes.
    static let frameCost = 64

    enum Resumption: Equatable {
        /// Goes to the helper now, in this order. Often nothing.
        case send([Data])
        /// Input is, or may be, missing, and nothing of what was held may be
        /// sent. `midLine`: the program may have the beginning of a line, or
        /// the user believes that it has.
        case lost(midLine: Bool)
    }

    private struct Frame: Equatable {
        var bytes: Data
        /// The position after it.
        var end: UInt64
    }

    private let limit: Int
    private var frames: [Frame] = []
    private var cost = 0
    /// The line as it was at `confirmed`.
    private var line = TypedLine()
    /// All input before this position is confirmed, or forgotten.
    private var confirmed: UInt64 = 0
    /// Input before this position may have reached the helper.
    private(set) var sent: UInt64 = 0
    private(set) var end: UInt64 = 0
    /// Input was forgotten before anything confirmed it.
    private var isIncomplete = false

    init(limit: Int = Self.defaultLimit) {
        self.limit = limit
    }

    /// Whether some of it never went to a connection.
    var hasUnsent: Bool { sent < end }

    /// `isSent`: it goes to the connection now, rather than waiting here.
    mutating func append(_ bytes: Data, isSent: Bool) {
        end += UInt64(bytes.count)
        if isSent { sent = end }
        frames.append(Frame(bytes: bytes, end: end))
        cost += bytes.count + Self.frameCost
        guard cost > limit else { return }
        // Down to half, so that this doesn't move the array for every key.
        var count = 0
        var left = cost
        while left > limit / 2 {
            left -= frames[count].bytes.count + Self.frameCost
            count += 1
        }
        forget(count)
        isIncomplete = true
    }

    /// The connection is gone, and its socket never took the last `count` bytes.
    mutating func takeBack(_ count: Int) {
        sent = max(confirmed, sent - min(sent, UInt64(count)))
    }

    /// The helper has read everything before `position`.
    mutating func confirm(upTo position: UInt64) {
        guard position >= confirmed else { return }
        isIncomplete = false
        forget(frames.firstIndex { $0.end > position } ?? frames.count)
    }

    /// The Terminal Session is open again, and the helper has `received` that
    /// much of the stream; nil when it doesn't know. `isStarting`: its shell
    /// may only just have started. `isSameHelper` false: `received` says
    /// nothing about what the helper of the lost connection got.
    mutating func resume(received: UInt64?, isStarting: Bool = false, isSameHelper: Bool = true) -> Resumption {
        if isSameHelper, let received, received <= sent, received == confirmed || frames.contains(where: { $0.end == received }) {
            forget(frames.firstIndex { $0.end > received } ?? frames.count)
            // The helper has closed a paste that was cut, so its rest would
            // arrive as typed lines.
            if line.isInsidePaste { return giveUp(received: received, midLine: true) }
            return .send(takeUnsent(at: received, isStarting: isStarting && received == 0))
        }
        var midLine = line.isUnfinished || isIncomplete
        var inDoubt = isIncomplete || (isSameHelper && received != nil)
        var probe = line
        for frame in frames where frame.end <= sent {
            inDoubt = inDoubt || probe.isInsidePaste || TypedKey.isTyped(frame.bytes)
            probe.feed(frame.bytes)
            midLine = midLine || probe.isUnfinished
        }
        if inDoubt || probe.isInsidePaste {
            for frame in frames where frame.end > sent { probe.feed(frame.bytes) }
            return giveUp(received: received, midLine: midLine || probe.isUnfinished)
        }
        // Only reports of the terminal are in doubt: out of date by now.
        forget(frames.firstIndex { $0.end > sent } ?? frames.count)
        return .send(takeUnsent(at: received ?? sent, isStarting: isStarting))
    }

    /// The caller sends the frames again through `append`.
    private mutating func takeUnsent(at position: UInt64, isStarting: Bool) -> [Data] {
        var rest = frames.map(\.bytes)
        if isStarting {
            // Ctrl-C would end a shell that hasn't set itself up yet. What it
            // follows is dropped, as the key asks for.
            var probe = line
            var keep = 0
            for (index, bytes) in rest.enumerated() {
                if !probe.isInsidePaste, PTYInputQueue.isControlC(bytes) { keep = index + 1 }
                probe.feed(bytes)
            }
            rest.removeFirst(keep)
        }
        clear(at: position)
        return rest
    }

    private mutating func giveUp(received: UInt64?, midLine: Bool) -> Resumption {
        // The helper's own count, when there is one, is what the next answer
        // goes on from. Else the bytes given up stay counted as sent.
        clear(at: received ?? sent)
        line = TypedLine(isUnfinished: midLine)
        return .lost(midLine: midLine)
    }

    private mutating func clear(at position: UInt64) {
        frames = []
        cost = 0
        isIncomplete = false
        confirmed = position
        sent = position
        end = position
    }

    private mutating func forget(_ count: Int) {
        guard count > 0 else { return }
        for frame in frames[..<count] {
            line.feed(frame.bytes)
            cost -= frame.bytes.count + Self.frameCost
        }
        confirmed = frames[count - 1].end
        sent = max(sent, confirmed)
        frames.removeFirst(count)
    }
}
