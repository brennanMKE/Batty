// LocalLogsSourceTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct LocalLogsSourceTests {
    private let launcher = FakeLogsLauncher()
    private let clock = TestClock()
    private let events = AsyncMailbox<LogsSourceEvent>()
    private let valid = LogsStreamSettings(predicate: "subsystem == \"com.example.app\"", level: .info)

    private func makeSource() -> LocalLogsSource {
        LocalLogsSource(launcher: launcher, clock: clock)
    }

    private func start(_ source: LocalLogsSource, settings: LogsStreamSettings? = nil, paused: Bool = false) {
        let events = events
        source.start(settings: settings ?? valid, paused: paused) { events.put($0) }
    }

    /// Pushes a first line and awaits `.started`.
    private func startStreaming(_ source: LocalLogsSource) async throws -> FakeLogsChild {
        start(source)
        let child = try #require(launcher.children.last)
        child.push([LogsFixtures.banner])
        #expect(await events.next() == .started)
        return child
    }

    /// Fires one flush tick and returns once the flush loop has finished it and is waiting again.
    private func tick() async {
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: LocalLogsSource.flushInterval) == 1)
        #expect(await clock.waitForSleepers(1))
    }

    @Test func invalidSettingsLaunchNothingAndRefuse() async {
        let source = makeSource()
        start(source, settings: .init(predicate: "   "))
        #expect(launcher.children.isEmpty)
        #expect(events.buffered == [.refused(message: "the predicate is empty")])
    }

    @Test func startPausedLaunchesNothing() {
        let source = makeSource()
        start(source, paused: true)
        #expect(launcher.children.isEmpty)
        #expect(events.buffered.isEmpty)
    }

    @Test func startedFollowsTheFirstLine() async throws {
        let source = makeSource()
        start(source)
        let child = try #require(launcher.children.first)
        #expect(child.executable.path == "/usr/bin/log")
        #expect(child.arguments == LogsCommand.arguments(valid))
        #expect(events.buffered.isEmpty)
        child.push([LogsFixtures.banner])
        #expect(await events.next() == .started)
        source.stop()
    }

    @Test func noBatchBeforeTheFirstTick() async throws {
        let source = makeSource()
        let child = try await startStreaming(source)
        child.push([LogsFixtures.line(message: "a")])
        #expect(events.buffered.isEmpty)
        await tick()
        #expect(await events.next() == .batch(entries: [LogsLineReader.entry(Data(LogsFixtures.line(message: "a").utf8))!], dropped: 0))
        source.stop()
    }

    @Test func aBurstIsDeliveredAtMostOncePerTick() async throws {
        let source = makeSource()
        let child = try await startStreaming(source)
        child.push((0..<10_000).map { LogsFixtures.line(message: "\($0)") })
        await tick()
        guard case .batch(let entries, let dropped) = await events.next() else {
            Issue.record("expected a batch")
            return
        }
        #expect(entries.count == 2_000)
        #expect(entries.first?.message == "8000")
        #expect(entries.last?.message == "9999")
        #expect(dropped == 8_000)
        await tick()
        #expect(events.buffered.isEmpty)
        source.stop()
    }

    @Test func nonZeroExitBeforeTheFirstLineSurfacesStderr() async throws {
        let source = makeSource()
        start(source)
        let child = try #require(launcher.children.first)
        child.exit(status: 64, stderr: "log: Bad predicate (Unable to parse the format string \"x\"): x\n")
        #expect(await events.next() == .refused(message: "log: Bad predicate (Unable to parse the format string \"x\"): x"))
    }

    @Test func nonZeroExitWithEmptyStderrNamesTheStatus() async throws {
        let source = makeSource()
        start(source)
        try #require(launcher.children.first).exit(status: 3)
        #expect(await events.next() == .refused(message: "log exited with status 3"))
    }

    @Test func exitAfterStartReportsEnded() async throws {
        let source = makeSource()
        let child = try await startStreaming(source)
        child.push([LogsFixtures.line(message: "last")])
        child.exit(status: 0)
        guard case .batch(let entries, _) = await events.next() else {
            Issue.record("expected the pending batch before the end")
            return
        }
        #expect(entries.map(\.message) == ["last"])
        #expect(await events.next() == .ended(message: "log exited with status 0"))
    }

    @Test func pauseTerminatesTheChildAndDeliversNothingAfter() async throws {
        let source = makeSource()
        let child = try await startStreaming(source)
        child.push([LogsFixtures.line(message: "before pause")])
        source.setPaused(true)
        #expect(child.stopCount == 1)
        child.push([LogsFixtures.line(message: "after pause")])
        child.exit(status: 15)
        #expect(await clock.advance(by: LocalLogsSource.flushInterval) == 0)

        source.setPaused(false)
        let fresh = try #require(launcher.children.last)
        #expect(fresh !== child)
        fresh.push([LogsFixtures.banner])
        #expect(await events.next() == .started)
        #expect(events.buffered.isEmpty)
        source.stop()
    }

    @Test func resumeLaunchesAFreshChildAndReportsStarted() async throws {
        let source = makeSource()
        start(source, paused: true)
        source.setPaused(false)
        source.setPaused(false)
        #expect(launcher.children.count == 1)
        try #require(launcher.children.first).push([LogsFixtures.banner])
        #expect(await events.next() == .started)
        source.stop()
    }

    @Test func restartReplacesTheChildAndIgnoresTheOldOnesOutput() async throws {
        let source = makeSource()
        let old = try await startStreaming(source)
        let next = LogsStreamSettings(predicate: "process == \"Batty\"", level: .debug)
        source.restart(settings: next)
        #expect(old.stopCount == 1)
        #expect(launcher.children.count == 2)
        let fresh = try #require(launcher.children.last)
        #expect(fresh.arguments == LogsCommand.arguments(next))

        old.push([LogsFixtures.line(message: "old")])
        old.exit(status: 15)
        fresh.push([LogsFixtures.banner, LogsFixtures.line(message: "new")])
        #expect(await events.next() == .started)
        await tick()
        guard case .batch(let entries, _) = await events.next() else {
            Issue.record("expected a batch")
            return
        }
        #expect(entries.map(\.message) == ["new"])
        source.stop()
    }

    @Test func restartWhilePausedOnlyStoresTheSettings() async throws {
        let source = makeSource()
        start(source, paused: true)
        let next = LogsStreamSettings(predicate: "process == \"Batty\"")
        source.restart(settings: next)
        #expect(launcher.children.isEmpty)
        source.setPaused(false)
        #expect(try #require(launcher.children.first).arguments == LogsCommand.arguments(next))
        source.stop()
    }

    @Test func stopIsFinalAndIdempotent() async throws {
        let source = makeSource()
        let child = try await startStreaming(source)
        source.stop()
        source.stop()
        #expect(child.stopCount == 1)
        source.setPaused(true)
        source.setPaused(false)
        source.restart(settings: valid)
        #expect(launcher.children.count == 1)
        child.exit(status: 0)
        #expect(events.buffered.isEmpty)
    }

    @Test func aLaunchFailureIsRefused() async {
        launcher.failsToLaunch = true
        let source = makeSource()
        start(source)
        guard case .refused(let message) = events.buffered.first else {
            Issue.record("expected a refusal")
            return
        }
        #expect(message.hasPrefix("Couldn't run log"))
    }

    // MARK: History

    private static let fixtureTime = LogTime("2026-12-10 00:54:40.695033-0800")!.date

    /// A fixture line `offset` seconds from `fixtureTime`.
    private static func line(_ message: String, offset: TimeInterval = 0) -> String {
        let micros = LogTime(fixtureTime.addingTimeInterval(offset)).microsecondsSince1970
        let stamp = LogTime(microsecondsSince1970: micros).description
        return LogsFixtures.line(message: message).replacingOccurrences(of: "2026-12-10 00:54:40.695033-0800", with: stamp)
    }

    private func request(_ settings: LogsStreamSettings? = nil, since: TimeInterval = -60, until: TimeInterval = 60)
        -> LogsHistoryRequest {
        LogsHistoryRequest(settings: settings ?? valid, since: Self.fixtureTime.addingTimeInterval(since),
                           until: Self.fixtureTime.addingTimeInterval(until))
    }

    private func makeHistorySource(gate: LocalLogsHistoryGate = LocalLogsHistoryGate(), historyClock: TestClock = TestClock(),
                                   outputCap: Int = LogsService.maxShowOutputBytes) -> LocalLogsSource {
        LocalLogsSource(launcher: launcher, clock: clock, historyGate: gate, historyClock: historyClock,
                        historyOutputCap: outputCap)
    }

    private func show(_ source: LocalLogsSource, _ request: LogsHistoryRequest? = nil,
                      into results: AsyncMailbox<LogsHistoryResult>) throws -> FakeLogsChild {
        let count = launcher.children.count
        source.showHistory(request ?? self.request()) { results.put($0) }
        try #require(launcher.children.count == count + 1)
        return launcher.children[count]
    }

    @Test func historyRunsLogShowWithStartEndLevelAndPredicate() throws {
        let since = Date(timeIntervalSince1970: 1_850_000_000.25)
        let until = Date(timeIntervalSince1970: 1_850_000_900.5)
        let predicate = "subsystem == \"com.example.app\""
        #expect(LogsCommand.showArguments(LogsStreamSettings(predicate: predicate), since: since, until: until)
            == ["show", "--style", "ndjson", "--start", "@1850000000", "--end", "@1850000901", "--predicate", predicate])
        #expect(LogsCommand.showArguments(LogsStreamSettings(predicate: predicate, level: .info), since: since, until: until)
            == ["show", "--style", "ndjson", "--start", "@1850000000", "--end", "@1850000901", "--info", "--predicate", predicate])
        #expect(LogsCommand.showArguments(LogsStreamSettings(predicate: predicate, level: .debug), since: since, until: until)
            == ["show", "--style", "ndjson", "--start", "@1850000000", "--end", "@1850000901", "--info", "--debug",
                "--predicate", predicate])

        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        let request = request()
        #expect(child.executable.path == "/usr/bin/log")
        #expect(child.arguments == LogsCommand.showArguments(valid, since: request.since, until: request.until))
        source.stop()
    }

    @Test func historyDeliversTheNewestRecordsWithinTheWindowAndCountsTheOlder() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        child.push([LogsFixtures.banner, Self.line("too early", offset: -61)])
        child.push((0..<2_005).map { Self.line("r\($0)", offset: Double($0) / 100) })
        child.push([Self.line("at until", offset: 60), Self.line("too late", offset: 61)])
        child.exit(status: 0)
        guard case .records(let entries, let olderLeftOut)? = await results.next() else {
            Issue.record("expected records")
            return
        }
        #expect(entries.count == 2_000)
        #expect(entries.first?.message == "r5")
        #expect(entries.last?.message == "r2004")
        #expect(olderLeftOut == 5)
        source.stop()
    }

    @Test func historyTooLongLineCountsAsLeftOut() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        child.push(Data((String(repeating: "x", count: LogsLineReader.maxLineBytes + 1) + "\n").utf8))
        child.push([Self.line("kept")])
        child.exit(status: 0)
        guard case .records(let entries, let olderLeftOut)? = await results.next() else {
            Issue.record("expected records")
            return
        }
        #expect(entries.map(\.message) == ["kept"])
        #expect(olderLeftOut == 1)
        source.stop()
    }

    @Test func historyRefusedPredicateDeliversLogsMessage() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        try show(source, into: results).exit(status: 64, stderr: "log: Bad predicate\n")
        #expect(await results.next() == .refused(.badQuery("log: Bad predicate")))
        source.stop()
    }

    @Test func historyNonzeroExitAfterLinesIsFailed() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        child.push([LogsFixtures.banner])
        child.exit(status: 9)
        #expect(await results.next() == .refused(.failed("log exited with status 9")))
        source.stop()
    }

    @Test func historyTimesOutAndReapsTheChild() async throws {
        let historyClock = TestClock()
        let gate = LocalLogsHistoryGate()
        let source = makeHistorySource(gate: gate, historyClock: historyClock)
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        #expect(await historyClock.waitForSleepers(1))
        #expect(await historyClock.advance(by: .seconds(LogsService.showTimeoutSeconds)) == 1)
        #expect(await results.next() == .refused(.timedOut))
        #expect(child.stopCount == 1)
        #expect(gate.running == 0)
        source.stop()
    }

    @Test func historyOutputPastTheCapIsTooLargeAndReapsTheChild() async throws {
        let gate = LocalLogsHistoryGate()
        let source = makeHistorySource(gate: gate, outputCap: 1_024)
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let child = try show(source, into: results)
        child.push((0..<20).map { Self.line("r\($0)") })
        #expect(await results.next() == .refused(.tooLarge))
        #expect(child.stopCount == 1)
        #expect(gate.running == 0)
        source.stop()
    }

    @Test func aThirdConcurrentHistoryIsBusy() throws {
        let gate = LocalLogsHistoryGate(limit: 2)
        let sources = (0..<3).map { _ in makeHistorySource(gate: gate) }
        sources.forEach { start($0) }
        let results = AsyncMailbox<LogsHistoryResult>()
        _ = try show(sources[0], into: results)
        _ = try show(sources[1], into: results)
        sources[2].showHistory(request()) { results.put($0) }
        #expect(results.buffered == [.refused(.busy)])
        #expect(gate.running == 2)
        sources.forEach { $0.stop() }
        #expect(gate.running == 0)
    }

    @Test func historyReleasesTheGateOnEveryEnd() async throws {
        let gate = LocalLogsHistoryGate()
        let historyClock = TestClock()
        let source = makeHistorySource(gate: gate, historyClock: historyClock)
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()

        try show(source, into: results).exit(status: 0)
        _ = await results.next()
        #expect(gate.running == 0)

        _ = try show(source, into: results)
        #expect(gate.running == 1)
        source.cancelHistory()
        #expect(gate.running == 0)

        _ = try show(source, into: results)
        #expect(await historyClock.waitForSleepers(1))
        #expect(await historyClock.advance(by: .seconds(LogsService.showTimeoutSeconds)) >= 1)
        #expect(await results.next() == .refused(.timedOut))
        #expect(gate.running == 0)

        _ = try show(source, into: results)
        #expect(gate.running == 1)
        source.stop()
        #expect(gate.running == 0)
    }

    @Test func historyLaunchFailureAndReplacementDoNotLeakAGateSlot() throws {
        let gate = LocalLogsHistoryGate(limit: 2)
        let source = makeHistorySource(gate: gate)
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()

        launcher.failsToLaunch = true
        source.showHistory(request()) { results.put($0) }
        guard case .refused(.failed(let message))? = results.buffered.first else {
            Issue.record("expected a failed refusal")
            return
        }
        #expect(message.hasPrefix("Couldn't run log"))
        #expect(gate.running == 0)

        launcher.failsToLaunch = false
        _ = try show(source, into: results)
        _ = try show(source, into: results)
        #expect(gate.running == 1)
        source.stop()
        #expect(gate.running == 0)
    }

    @Test func cancelHistoryReapsAndDeliversNothing() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let first = try show(source, into: results)
        source.cancelHistory()
        #expect(first.stopCount == 1)
        first.push([Self.line("late")])
        first.exit(status: 0)
        // A later load's answer is delivered after anything the cancelled one queued.
        try show(source, into: results).exit(status: 0)
        #expect(await results.next() == .records([], olderLeftOut: 0))
        #expect(results.buffered.isEmpty)
        source.stop()
    }

    @Test func pauseRestartAndStopCancelHistory() throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let first = try show(source, into: results)
        source.setPaused(true)
        #expect(first.stopCount == 1)
        source.setPaused(false)
        let second = try show(source, into: results)
        source.restart(settings: valid)
        #expect(second.stopCount == 1)
        let third = try show(source, into: results)
        source.stop()
        #expect(third.stopCount == 1)
        #expect(results.buffered.isEmpty)
    }

    @Test func aSecondHistoryCancelsTheFirst() async throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        let first = try show(source, into: results)
        let second = try show(source, into: results)
        #expect(first.stopCount == 1)
        first.exit(status: 0)
        second.push([Self.line("second")])
        second.exit(status: 0)
        guard case .records(let entries, _)? = await results.next() else {
            Issue.record("expected records")
            return
        }
        #expect(entries.map(\.message) == ["second"])
        #expect(results.buffered.isEmpty)
        source.stop()
    }

    @Test func historyWhilePausedIsIgnored() {
        let source = makeHistorySource()
        start(source, paused: true)
        let results = AsyncMailbox<LogsHistoryResult>()
        source.showHistory(request()) { results.put($0) }
        #expect(launcher.children.isEmpty)
        #expect(results.buffered.isEmpty)
        source.stop()
    }

    @Test func historyChildIsLabelledLogShow() throws {
        let source = makeHistorySource()
        start(source)
        let results = AsyncMailbox<LogsHistoryResult>()
        #expect(try show(source, into: results).label == "log-show")
        #expect(launcher.children.first?.label == "log-stream")
        source.stop()
    }
}
