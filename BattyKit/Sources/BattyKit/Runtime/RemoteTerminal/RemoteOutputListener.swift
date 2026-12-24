// RemoteOutputListener.swift

import BelfryProtocol
import Foundation
import HostProtocol

/// Reads a remote terminal's output for a Tab that hasn't been shown: finds the
/// alerts and follows the modes, and keeps none of the output.
nonisolated struct RemoteOutputListener {
    /// The output offset just past the last byte read; nil until a stream said
    /// where its replay starts.
    private(set) var offset: UInt64?
    /// The terminal's modes at `offset`; nil when they can't be known.
    private(set) var modes: OutputModeTracker?
    private var scanner = TerminalAlertScanner()
    /// The offset of the current stream's next byte; nil when the server
    /// doesn't say.
    private(set) var next: UInt64?
    private var replayBegan = false
    /// The current replay continues what was read before, so an alert in it is
    /// one that nobody has heard.
    private var replayRings = false
    private var startsInUnknownPlace = false

    init(savedModes: SavedTerminalModes?) {
        modes = savedModes.map { OutputModeTracker($0) } ?? OutputModeTracker()
    }

    /// Where the next stream's replay should start.
    var since: UInt64 { offset ?? modes?.position ?? 0 }

    mutating func startStream() {
        next = nil
        replayBegan = false
        replayRings = false
        startsInUnknownPlace = false
    }

    /// The server counts its output from somewhere else now.
    mutating func forgetPlace() {
        offset = nil
        modes = nil
        scanner = TerminalAlertScanner()
    }

    mutating func startReplay(at position: ReplayPosition) {
        replayBegan = true
        replayRings = offset != nil
        next = position.start
        let read = since
        if modes == nil { modes = OutputModeTracker() }
        if position.start > read {
            // The output in between is gone.
            scanner.skip(to: position.start)
            modes?.skip(to: position.start)
            startsInUnknownPlace = true
        } else if offset == nil {
            scanner.skip(to: read)
        }
    }

    mutating func replay(_ data: Data) -> [TerminalAlert] {
        startUnplacedReplayIfNeeded()
        let alerts = read(data)
        return replayRings ? alerts : []
    }

    mutating func endReplay() {
        startUnplacedReplayIfNeeded()
        if let next, offset == nil { offset = next }
    }

    mutating func output(_ data: Data) -> [TerminalAlert] {
        read(data)
    }

    /// A server that doesn't say where the replay starts: nothing in it can be
    /// told from what was read before.
    private mutating func startUnplacedReplayIfNeeded() {
        guard !replayBegan else { return }
        replayBegan = true
        forgetPlace()
    }

    private mutating func read(_ data: Data) -> [TerminalAlert] {
        var unread = data
        if let start = next {
            next = start + UInt64(data.count)
            if startsInUnknownPlace {
                startsInUnknownPlace = false
                let dropped = ReplayBoundary.dropCount(data, newlineFallback: false)
                unread = Data(data.dropFirst(dropped))
                scanner.skip(to: start + UInt64(dropped))
                modes?.skip(to: start + UInt64(dropped))
            } else if start < scanner.position {
                unread = Data(data.dropFirst(Int(clamping: scanner.position - start)))
            }
        }
        var alerts: [TerminalAlert] = []
        scanner.feed(unread) { alert, _ in alerts.append(alert) }
        if next != nil {
            modes?.feed(unread)
            offset = scanner.position
        }
        return alerts
    }
}
