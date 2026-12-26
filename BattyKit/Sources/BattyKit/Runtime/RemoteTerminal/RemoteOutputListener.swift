// RemoteOutputListener.swift

import BelfryProtocol
import Foundation
import HostProtocol

/// Reads a remote terminal's output as it arrives and finds each alert once,
/// whatever is sent again. For a Tab that hasn't been shown it also follows the
/// modes. It keeps none of the output.
///
/// The first replay after a relaunch holds what rang while Batty was closed:
/// everything past the offset that the layout saved (`alertsReportedTo`).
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
    /// Every alert up to this offset was reported. Moves only when one is, at a
    /// replay's end and by `noteAllHeard`, so ordinary output doesn't change
    /// the layout that it is saved in.
    private var reportedTo: UInt64?
    /// As saved by the last launch, until the first replay has ended.
    private var savedReportedTo: UInt64?
    private var missed: [TerminalAlert] = []

    /// For a Tab whose modes the bridge follows as it draws.
    init(alertsReportedTo: UInt64? = nil) {
        followsModes = false
        savedReportedTo = alertsReportedTo
    }

    init(savedModes: SavedTerminalModes?, alertsReportedTo: UInt64? = nil) {
        followsModes = true
        modes = savedModes.map { OutputModeTracker($0) } ?? OutputModeTracker()
        savedReportedTo = alertsReportedTo
    }

    /// Where the next stream's replay should start.
    var since: UInt64 { offset ?? min(modes?.position ?? 0, savedReportedTo ?? .max) }

    /// For the layout; nil when the place isn't known.
    var alertsReportedTo: UInt64? { reportedTo ?? savedReportedTo }

    /// Everything read so far was reported: the next launch needs only what
    /// comes after it.
    mutating func noteAllHeard() {
        if isPlaced, next != nil { reportedTo = scanner.resumePosition }
    }

    /// What rang while Batty was closed; once, after the first replay.
    mutating func takeMissed(at date: Date) -> MissedAlerts? {
        guard isPlaced, !missed.isEmpty else { return nil }
        defer { missed = [] }
        return missed.reduce(into: MissedAlerts()) { $0.note($1, at: date) }
    }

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
        reportedTo = nil
        savedReportedTo = nil
        missed = []
    }

    /// `serverModes`: what the server says about the modes at `position.start`.
    mutating func startReplay(at position: ReplayPosition, serverModes: RemoteServerModes? = nil) {
        replayBegan = true
        replayRings = isPlaced
        next = position.start
        // The server counts anew, so the saved offset means nothing.
        if let saved = savedReportedTo, saved > position.end { savedReportedTo = nil }
        let read = since
        // Before the place moves on: it tells whether what is known is older.
        if followsModes, let serverModes, let told = serverModes.tracker(at: position.start, end: position.end, known: modes) { modes = told }
        if modes == nil, followsModes { modes = OutputModeTracker() }
        if position.start > read {
            // The output in between is gone.
            scanner.skip(to: position.start)
            skipModes(to: position.start)
            startsInUnknownPlace = true
        } else if offset == nil {
            scanner.skip(to: read)
        }
    }

    mutating func replay(_ data: Data) {
        startUnplacedReplayIfNeeded()
        for (alert, end) in read(data) {
            if replayRings {
                if alert == .bell { replayedBell = true } else { replayedNotification = alert }
            } else if !isPlaced, let savedReportedTo, end > savedReportedTo {
                // The last of each kind counts.
                missed.removeAll { ($0 == .bell) == (alert == .bell) }
                missed.append(alert)
            }
        }
    }

    /// The new alerts in the replay, also in one before it that broke off.
    mutating func endReplay() -> [TerminalAlert] {
        startUnplacedReplayIfNeeded()
        if let next {
            // The end lies before what was read: the server counts anew.
            if offset == nil || next < scanner.position {
                scanner.skip(to: next)
                if let known = modes?.position, known > next { modes?.skip(to: next) }
                offset = next
            }
            isPlaced = true
            reportedTo = scanner.resumePosition
            savedReportedTo = nil
        }
        defer {
            replayedBell = false
            replayedNotification = nil
        }
        return (replayedBell ? [.bell] : []) + (replayedNotification.map { [$0] } ?? [])
    }

    mutating func output(_ data: Data) -> [TerminalAlert] {
        let found = read(data)
        if next != nil, isPlaced, let last = found.last { reportedTo = last.end }
        return found.map(\.alert)
    }

    private mutating func skipModes(to position: UInt64) {
        if let known = modes?.position, known < position { modes?.skip(to: position) }
    }

    /// A server that doesn't say where the replay starts: nothing in it can be
    /// told from what was read before.
    private mutating func startUnplacedReplayIfNeeded() {
        guard !replayBegan else { return }
        replayBegan = true
        forgetPlace()
    }

    private mutating func read(_ data: Data) -> [(alert: TerminalAlert, end: UInt64)] {
        var unread = data
        if let start = next {
            next = start + UInt64(data.count)
            if startsInUnknownPlace {
                startsInUnknownPlace = false
                let dropped = ReplayBoundary.dropCount(data, newlineFallback: false)
                unread = Data(data.dropFirst(dropped))
                scanner.skip(to: start + UInt64(dropped))
                skipModes(to: start + UInt64(dropped))
            } else if start < scanner.position {
                unread = Data(data.dropFirst(Int(clamping: scanner.position - start)))
            }
        }
        var alerts: [(alert: TerminalAlert, end: UInt64)] = []
        scanner.feed(unread) { alert, end in alerts.append((alert, end)) }
        if let next {
            // A replay can start before the saved modes, for its alerts, and
            // before what was read, when the server counts anew.
            let start = next - UInt64(data.count)
            if let known = modes?.position { modes?.feed(Data(data.dropFirst(Int(clamping: known - min(known, start))))) }
            offset = scanner.position
        }
        return alerts
    }
}
