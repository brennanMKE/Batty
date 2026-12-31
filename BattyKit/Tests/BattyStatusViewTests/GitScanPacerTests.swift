// GitScanPacerTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct GitScanPacerTests {
    private static func ms(_ value: Int) -> Duration { .milliseconds(value) }

    /// Had one scan, from 0 to `length`, that found something.
    private func afterAScan(length: Duration = .milliseconds(100)) -> GitScanPacer {
        var pacer = GitScanPacer()
        pacer.ask()
        pacer.scanStarted(at: .zero)
        pacer.scanEnded(at: length, foundSomethingNew: true)
        return pacer
    }

    /// Backing off: the last of its scans started at 3 s.
    private func backingOff() -> GitScanPacer {
        var pacer = afterAScan()
        for second in 1...3 {
            pacer.noteChange(.files, at: .seconds(second) - Self.ms(500))
            pacer.scanStarted(at: .seconds(second))
            pacer.scanEnded(at: .seconds(second) + Self.ms(100), foundSomethingNew: false)
        }
        return pacer
    }

    @Test func nothingIsDueWithoutAChange() {
        #expect(GitScanPacer().nextStart == nil)
        #expect(afterAScan().nextStart == nil)
    }

    @Test func waitsForAQuietMoment() {
        var pacer = afterAScan()
        pacer.noteChange(.files, at: .seconds(10))
        #expect(pacer.nextStart == .seconds(10) + Self.ms(400))
        pacer.noteChange(.files, at: .seconds(10) + Self.ms(300))
        #expect(pacer.nextStart == .seconds(10) + Self.ms(700))
    }

    @Test func neverWaitsLongerThanASecond() {
        var pacer = afterAScan()
        for step in 0..<20 { pacer.noteChange(.files, at: .seconds(10) + Self.ms(step * 150)) }
        #expect(pacer.nextStart == .seconds(11))
    }

    @Test func keepsASecondBetweenStarts() {
        var pacer = afterAScan()
        pacer.noteChange(.git, at: Self.ms(200))
        #expect(pacer.nextStart == .seconds(1))
    }

    @Test func aSlowScanStretchesThePause() {
        var pacer = afterAScan(length: .seconds(2))
        pacer.noteChange(.git, at: .seconds(2))
        #expect(pacer.nextStart == .seconds(8))
    }

    /// A scan longer than the limit is followed by a rest too.
    @Test(arguments: [15, 60])
    func theRestAfterAScanHasALimit(_ length: Int) {
        var pacer = afterAScan(length: .seconds(length))
        pacer.noteChange(.git, at: .seconds(length))
        #expect(pacer.nextStart == .seconds(length + 20))
    }

    @Test func backsOffAfterThreeUnchangedScans() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(3500))
        #expect(pacer.nextStart == .seconds(8))
    }

    @Test func aGitChangeEndsTheBackOff() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(3500))
        pacer.noteChange(.git, at: Self.ms(3600))
        #expect(pacer.nextStart == .seconds(4))
    }

    @Test func aNewResultEndsTheBackOff() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(3500))
        pacer.scanStarted(at: .seconds(8))
        pacer.scanEnded(at: Self.ms(8100), foundSomethingNew: true)
        pacer.noteChange(.files, at: Self.ms(8200))
        #expect(pacer.nextStart == .seconds(9))
    }

    @Test func aQuietTimeEndsTheBackOff() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(8100))
        pacer.scanStarted(at: Self.ms(8500))
        pacer.scanEnded(at: Self.ms(8600), foundSomethingNew: false)
        pacer.noteChange(.files, at: Self.ms(8700))
        #expect(pacer.nextStart == Self.ms(9500))
    }

    /// Changes that a scan causes itself come while it runs or right after
    /// it, however far apart the scans are.
    @Test func aChangeDuringAScanIsNotAQuietTime() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(3050))
        pacer.scanStarted(at: Self.ms(8200))
        pacer.noteChange(.files, at: Self.ms(8250))
        pacer.scanEnded(at: Self.ms(8300), foundSomethingNew: false)
        #expect(pacer.nextStart == Self.ms(13200))
    }

    @Test func aChangeRightAfterAScanIsNotAQuietTime() {
        var pacer = backingOff()
        pacer.noteChange(.files, at: Self.ms(3200))
        pacer.scanStarted(at: .seconds(8))
        pacer.scanEnded(at: Self.ms(8100), foundSomethingNew: false)
        pacer.noteChange(.files, at: Self.ms(8250))
        #expect(pacer.nextStart == .seconds(13))
    }

    @Test func refreshIgnoresThePause() {
        var pacer = backingOff()
        pacer.ask()
        #expect(pacer.nextStart == .zero)
        pacer.scanStarted(at: Self.ms(3200))
        #expect(pacer.nextStart == nil)
    }
}
