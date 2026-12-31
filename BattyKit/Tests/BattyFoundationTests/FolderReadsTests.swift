// FolderReadsTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport

@MainActor
struct FolderReadsTests {
    private let held = HeldFolders()

    /// The number of entries in `path`, asked for as its own caller.
    private func ask(_ path: String, atMost limit: Duration = FolderReads.waitLimit) -> Task<Int?, Never> {
        let reads = held.reads
        let disk = held.disk.disk
        return Task { await reads.read(path, .listing, atMost: limit) { disk.list(path)?.count ?? 0 } }
    }

    @Test func readsRunOffTheMainThread() async {
        held.disk.addFolder("/a", ["x", "y"])
        #expect(await ask("/a").value == 2)
        #expect(held.disk.count(.list, "/a") == 1)
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func callersOfOneFolderShareOneRead() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/a", ["x"])
        held.disk.hold("/a")
        let first = ask("/a")
        #expect(await held.disk.started.next() == "/a")
        let second = ask("/a")
        // Two callers and the read's own limit.
        #expect(await held.clock.waitForSleepers(3))
        held.disk.release("/a")
        #expect(await first.value == 1)
        #expect(await second.value == 1)
        #expect(held.disk.count(.list, "/a") == 1)
    }

    @Test func aHeldReadAnswersNilAtTheLimit() async {
        defer { held.disk.releaseAll() }
        held.disk.hold("/a")
        let asked = ask("/a")
        #expect(await held.disk.started.next() == "/a")
        #expect(await held.clock.waitForSleepers(2))
        #expect(await held.clock.advance(by: .milliseconds(900)) == 0)
        await held.clock.advance(by: .milliseconds(100))
        #expect(await asked.value == nil)
    }

    @Test func anOverdueReadGivesUpItsPlace() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/b", ["x"])
        for index in 0..<FolderReads.runningLimit {
            held.disk.hold("/a\(index)")
            _ = ask("/a\(index)")
            #expect(await held.disk.started.next() != nil)
        }
        let waiting = ask("/b", atMost: .seconds(3))
        #expect(await held.clock.waitForSleepers(FolderReads.runningLimit * 2 + 1))
        #expect(held.threads.value == FolderReads.runningLimit)
        await held.clock.advance(by: .seconds(1))
        #expect(await waiting.value == 1)
    }

    @Test func twentyFoldersOnOneDeadShareStartOneThread() async {
        defer { held.disk.releaseAll() }
        held.disk.hold("/Volumes/Dead")
        let asked = (0..<20).map { ask("/Volumes/Dead/\($0)") }
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(21))
        #expect(held.threads.value == 1)
        await held.clock.advance(by: .seconds(1))
        for task in asked { #expect(await task.value == nil) }
        #expect(held.threads.value == 1)
    }

    private func makeOverdue(_ path: String) async {
        held.disk.hold(path)
        let asked = ask(path)
        #expect(await held.disk.started.next() == path)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        #expect(await asked.value == nil)
    }

    @Test func anAreaWithAnOverdueReadAnswersNilAtOnce() async {
        defer { held.disk.releaseAll() }
        await makeOverdue("/Volumes/Dead/app")
        // Time doesn't move: these return without waiting for the limit.
        #expect(await ask("/Volumes/Dead/app").value == nil)
        #expect(await ask("/Volumes/Dead/other", atMost: .seconds(3)).value == nil)
        #expect(held.threads.value == 1)
        #expect(held.clock.pendingCount == 0)
    }

    @Test func anAreaIsUsedAgainAfterItsReadReturns() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/Volumes/Dead/app", ["x"])
        await makeOverdue("/Volumes/Dead/app")
        held.disk.releaseAll()
        #expect(await held.returned.next() == "/Volumes/Dead/app")
        #expect(await ask("/Volumes/Dead/app").value == 1)
    }

    @Test func aDeadShareDoesNotHoldUpALocalFolder() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/Users/test/app", ["x"])
        held.disk.hold("/Volumes/Dead")
        _ = ask("/Volumes/Dead/app")
        #expect(await held.disk.started.next() != nil)
        #expect(await ask("/Users/test/app").value == 1)
    }

    @Test func aQueuedReadNobodyWaitsForNeverStarts() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/Volumes/Slow/a", ["x"])
        held.disk.addFolder("/Volumes/Slow/b", ["x"])
        held.disk.hold("/Volumes/Slow/a")
        let first = ask("/Volumes/Slow/a")
        #expect(await held.disk.started.next() != nil)
        let second = ask("/Volumes/Slow/b")
        #expect(await held.clock.waitForSleepers(3))
        second.cancel()
        #expect(await second.value == nil)
        held.disk.releaseAll()
        #expect(await first.value == 1)
        #expect(held.disk.count(.list, "/Volumes/Slow/b") == 0)
        #expect(held.threads.value == 1)
    }

    @Test func overdueReadsStopAtTheCeiling() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/free", ["x"])
        for index in 0..<FolderReads.overdueLimit { await makeOverdue("/a\(index)") }
        #expect(await ask("/free").value == nil)
        #expect(held.threads.value == FolderReads.overdueLimit)
        held.disk.release("/a0")
        #expect(await held.returned.next() == "/a0")
        #expect(await ask("/free").value == 1)
    }

    /// `TestClock` whose date can be set, as somebody or a time server does.
    private nonisolated final class SettableClock: SchedulingClock, @unchecked Sendable {
        let base = TestClock()
        private let lock = NSLock()
        private var offset: TimeInterval = 0
        func setBack(by seconds: TimeInterval) { lock.withLock { offset -= seconds } }
        var now: Date { base.now.addingTimeInterval(lock.withLock { offset }) }
        private var busy = Duration.zero
        /// Time passes while nothing else gets to run.
        func passWhileBusy(_ duration: Duration) { lock.withLock { busy += duration } }
        var uptime: Duration { base.uptime + lock.withLock { busy } }
        func sleep(for duration: Duration) async { await base.sleep(for: duration) }
        func sleepStrictly(for duration: Duration) async { await base.sleepStrictly(for: duration) }
    }

    @Test func aClockSetBackStillMakesAReadOverdue() async {
        defer { held.disk.releaseAll() }
        let clock = SettableClock()
        let reads = FolderReads(clock: clock, homeDirectory: "/Users/test")
        let disk = held.disk.disk
        func ask() -> Task<Int?, Never> {
            Task { await reads.read("/Volumes/Dead/a", .listing) { disk.list("/Volumes/Dead/a")?.count ?? 0 } }
        }
        held.disk.hold("/Volumes/Dead")
        let first = ask()
        #expect(await held.disk.started.next() != nil)
        #expect(await clock.base.waitForSleepers(2))
        clock.setBack(by: 3600)
        await clock.base.advance(by: .seconds(1))
        #expect(await first.value == nil)
        #expect(await endsAtOnce(ask(), clock.base), "the share is known not to answer")
    }

    /// The answer came while the main thread was busy for longer than the limit.
    @Test func aBusyMainThreadDoesNotLoseAnAnswer() async {
        let clock = SettableClock()
        let reads = FolderReads(clock: clock, homeDirectory: "/Users/test") { work in
            clock.passWhileBusy(.seconds(60))
            work()
        }
        #expect(await reads.read("/a", .listing) { 7 } == 7)
    }

    @Test func aReadTheMacSleptThroughIsNotOverdue() async {
        defer { held.disk.releaseAll() }
        held.disk.addFolder("/Volumes/Work/a", ["x"])
        held.disk.addFolder("/Volumes/Work/b", ["x", "y"])
        held.disk.hold("/Volumes/Work/a")
        let first = ask("/Volumes/Work/a")
        #expect(await held.disk.started.next() == "/Volumes/Work/a")
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.sleepMac(for: .seconds(3600))
        // Both wait on for the time that is left.
        #expect(await held.clock.waitForSleepers(2))
        let second = ask("/Volumes/Work/b")
        #expect(await held.clock.waitForSleepers(3), "asked, not turned away")
        held.disk.releaseAll()
        #expect(await first.value == 1)
        #expect(await second.value == 2)
    }

    @Test func aReadStillHeldAfterTheMacSleptBecomesOverdue() async {
        defer { held.disk.releaseAll() }
        held.disk.hold("/Volumes/Dead")
        let first = ask("/Volumes/Dead/a")
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.sleepMac(for: .seconds(3600))
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        #expect(await first.value == nil)
        #expect(await endsAtOnce(ask("/Volumes/Dead/b"), held.clock))
        #expect(held.threads.value == 1)
    }

    /// Whether `question` ends without waiting for the clock, which nothing
    /// else may be doing.
    private func endsAtOnce(_ question: Task<Int?, Never>, _ clock: TestClock) async -> Bool {
        let outcome = AsyncMailbox<Bool>()
        let ended = Task {
            _ = await question.value
            outcome.put(true)
        }
        let waits = Task {
            await clock.waitForSleepers(1)
            outcome.put(false)
        }
        let first = await outcome.next()
        // Lets the loser end too.
        question.cancel()
        let last = Task { await clock.sleep(for: .seconds(1)) }
        await waits.value
        last.cancel()
        await ended.value
        return first == true
    }

    @Test func areasAreFoundLexically() {
        func area(_ path: String) -> String { FolderReads.area(of: path, homeDirectory: "/Users/test") }
        #expect(area("/Volumes/Work/app/src") == "/Volumes/Work")
        #expect(area("/Volumes/Work") == "/Volumes/Work")
        #expect(area("/Network/Servers/box/app") == "/Network/Servers/box")
        #expect(area("/Users/test/Library/CloudStorage/Dropbox/a/b") == "/Users/test/Library/CloudStorage/Dropbox")
        #expect(area("/Users/test/Library/Mobile Documents/com~apple~CloudDocs/a") == "/Users/test/Library/Mobile Documents/com~apple~CloudDocs")
        #expect(area("/Users/test/Developer/app") == "/Users/test/Developer/app")
        #expect(area("/Users/other/Library/CloudStorage/Dropbox/a") == "/Users/other/Library/CloudStorage/Dropbox/a")
    }
}
