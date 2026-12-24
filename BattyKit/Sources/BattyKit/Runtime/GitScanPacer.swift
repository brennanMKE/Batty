// GitScanPacer.swift

import Foundation

/// Decides when a local Git Status Pane asks git again. It has no timer and no
/// clock: every call gets the time, and the source sleeps until `nextStart`.
public nonisolated struct GitScanPacer: Sendable, Equatable {
    /// A scan waits for this long without a change…
    static let quiet = Duration.milliseconds(400)
    /// …but no longer than this after the first one.
    static let longestWait = Duration.seconds(1)
    static let shortestPause = Duration.seconds(1)
    /// After a scan git rests for this many times the scan's length…
    static let restPerScanLength = 3
    /// …but no longer than this. Counted from the scan's end, so that scans
    /// longer than this don't follow each other without a rest.
    static let longestRest = Duration.seconds(20)
    /// This many scans in a row that found nothing new start the back-off.
    static let unchangedLimit = 3
    /// The pause while backing off, and the quiet time that ends it.
    static let backOff = Duration.seconds(5)

    private var firstChange: Duration?
    private var lastChange: Duration?
    private var lastStart: Duration?
    private var lastEnd: Duration?
    private var lastLength = Duration.zero
    private var unchangedScans = 0
    private(set) var isAsked = false

    public init() {}

    /// When the next scan starts; nil when none is due, `.zero` for at once.
    /// Not meant for the time while a scan runs.
    public var nextStart: Duration? {
        if isAsked { return .zero }
        guard let firstChange, let lastChange else { return nil }
        let due = min(lastChange + Self.quiet, firstChange + Self.longestWait)
        guard let lastStart, let lastEnd else { return due }
        let pause = unchangedScans >= Self.unchangedLimit ? Self.backOff : Self.shortestPause
        return max(due, lastStart + pause, lastEnd + min(Self.longestRest, lastLength * Self.restPerScanLength))
    }

    /// The user asked, or the Pane was shown.
    public mutating func ask() {
        isAsked = true
    }

    public mutating func noteChange(_ event: GitWatchEvent, at now: Duration) {
        // Counted from the last scan too: a change that the scan itself
        // caused, while it ran or after, would otherwise look like one after a
        // quiet time.
        let last = max(lastChange ?? .zero, lastStart ?? .zero, lastEnd ?? .zero)
        if event == .git || now - last >= Self.backOff { unchangedScans = 0 }
        firstChange = firstChange ?? now
        lastChange = now
    }

    public mutating func scanStarted(at now: Duration) {
        isAsked = false
        firstChange = nil
        lastStart = now
    }

    public mutating func scanEnded(at now: Duration, foundSomethingNew: Bool) {
        lastEnd = now
        lastLength = now - (lastStart ?? now)
        unchangedScans = foundSomethingNew ? 0 : unchangedScans + 1
    }
}
