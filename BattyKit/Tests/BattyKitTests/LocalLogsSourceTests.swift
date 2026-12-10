// LocalLogsSourceTests.swift

import Foundation
import Testing
@testable import BattyKit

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
}
