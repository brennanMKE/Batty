// RemoteOutputListener.swift

import BelfryProtocol
import Foundation
import HostProtocol

/// Reads a remote terminal's output as it arrives and finds each alert once,
/// whatever is sent again. For a Tab that hasn't been shown it also follows the
/// modes. It keeps none of the output.
nonisolated struct RemoteOutputListener {
    /// The output offset just past the last byte read; nil until a stream said
    /// where its replay starts.
    private(set) var offset: UInt64?
    /// The terminal's modes at `offset`; nil when they can't be known.
    private(set) var modes: OutputModeTracker?
    private var followsModes: Bool
    private var scanner = TerminalAlertScanner()
    /// The offset of the current stream's next byte; nil when the server
    /// doesn't say.
    private(set) var next: UInt64?
    private var replayBegan = false
    /// A replay has ended at a known offset, so an alert after that offset is
    /// one that nobody has heard.
    private var isPlaced = false
    /// The current replay continues what was read before.
    private var replayRings = false
    /// Of the alerts in a replay, one bell and the last notification count.
    private var replayedBell = false
    private var replayedNotification: TerminalAlert?
    private var startsInUnknownPlace = false

    /// For a Tab whose modes the bridge follows as it draws.
    init() {
        followsModes = false
    }

    init(savedModes: SavedTerminalModes?) {
        followsModes = true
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

    /// The Tab is drawn from here on.
    mutating func stopFollowingModes() {
        followsModes = false
        modes = nil
    }

    /// The server counts its output from somewhere else now.
    mutating func forgetPlace() {
        offset = nil
        isPlaced = false
        modes = nil
        scanner = TerminalAlertScanner()
    }

    mutating func startReplay(at position: ReplayPosition) {
        replayBegan = true
        replayRings = isPlaced
        next = position.start
        let read = since
        if modes == nil, followsModes { modes = OutputModeTracker() }
        if position.start > read {
            // The output in between is gone.
            scanner.skip(to: position.start)
            modes?.skip(to: position.start)
            startsInUnknownPlace = true
        } else if offset == nil {
            scanner.skip(to: read)
        }
    }

    mutating func replay(_ data: Data) {
        startUnplacedReplayIfNeeded()
        let alerts = read(data)
        guard replayRings else { return }
        for alert in alerts {
            if alert == .bell { replayedBell = true } else { replayedNotification = alert }
        }
    }

    /// The new alerts in the replay, also in one before it that broke off.
    mutating func endReplay() -> [TerminalAlert] {
        startUnplacedReplayIfNeeded()
        if let next {
            // The end lies before what was read: the server counts anew.
            if offset == nil || next < scanner.position {
                scanner.skip(to: next)
                offset = next
            }
            isPlaced = true
        }
        defer {
            replayedBell = false
            replayedNotification = nil
        }
        return (replayedBell ? [.bell] : []) + (replayedNotification.map { [$0] } ?? [])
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
