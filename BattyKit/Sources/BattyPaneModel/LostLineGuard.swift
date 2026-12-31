// LostLineGuard.swift

import Foundation

/// After input was, or may have been, lost in the middle of a line: `./x`
/// with Return must not run where `rm -rf ./x` was typed. What is typed goes
/// through, so that the user sees it and full-screen programs go on; only the
/// next Return doesn't.
nonisolated package struct LostLineGuard: Sendable, Equatable {
    /// Without typing for this long, the user has seen what is missing.
    package static let pause = Duration.seconds(3)

    package private(set) var isArmed = false
    private var line = TypedLine()
    private var lastTyped = Duration.zero

    package init() {}

    /// `now` is uptime.
    package mutating func arm(at now: Duration) {
        isArmed = true
        line = TypedLine()
        lastTyped = now
    }

    /// Whether to keep `data` back, the whole write. True once: after that,
    /// and after Ctrl-C or a pause, everything goes through.
    package mutating func holdsBack(_ data: Data, at now: Duration) -> Bool {
        guard isArmed, line.isInsidePaste || TypedKey.isTyped(data) else { return false }
        guard line.isInsidePaste || now - lastTyped < Self.pause else {
            isArmed = false
            return false
        }
        lastTyped = now
        var next = line
        if next.feed(data) {
            // The rest of a paste whose beginning is kept back would run line
            // by line, so that is kept back too.
            isArmed = next.isInsidePaste
            line = TypedLine()
            return true
        }
        line = next
        // Ctrl-C.
        if !next.isUnfinished { isArmed = false }
        return false
    }
}
