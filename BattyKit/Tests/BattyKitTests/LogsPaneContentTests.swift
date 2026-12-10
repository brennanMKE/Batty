// LogsPaneContentTests.swift

import BelfryProtocol
import Darwin
import Foundation
import Observation
import Testing
@testable import BattyKit

/// Records what `LogsPaneContent` asks of its source and lets a test send events.
@MainActor
final class FakeLogsSource: LogsSource {
    enum Call: Equatable {
        case start(LogsStreamSettings, paused: Bool)
        case setPaused(Bool)
        case restart(LogsStreamSettings)
        case stop
    }

    private(set) var calls: [Call] = []
    private var onEvent: (@MainActor (LogsSourceEvent) -> Void)?

    func start(settings: LogsStreamSettings, paused: Bool, onEvent: @escaping @MainActor (LogsSourceEvent) -> Void) {
        calls.append(.start(settings, paused: paused))
        self.onEvent = onEvent
    }

    func setPaused(_ paused: Bool) { calls.append(.setPaused(paused)) }
    func restart(settings: LogsStreamSettings) { calls.append(.restart(settings)) }
    func stop() { calls.append(.stop) }

    func send(_ event: LogsSourceEvent) { onEvent?(event) }
}

private nonisolated final class ObservedFlag: @unchecked Sendable {
    var fired = false
}

@MainActor
struct LogsPaneContentTests {
    private let source = FakeLogsSource()
    private let valid = LogsStreamSettings(predicate: "subsystem == \"com.example\"", level: .info)

    private func makeContent(_ settings: LogsStreamSettings? = nil) -> LogsPaneContent {
        LogsPaneContent(settings: settings ?? valid, source: source)
    }

    @Test func setUpVisibleStartsTheSourceUnpaused() {
        let content = makeContent()
        content.setUp(visible: true)
        #expect(source.calls == [.start(valid, paused: false)])
        #expect(content.status == .starting)
        content.tearDown()
    }

    @Test func setUpHiddenStartsPaused() {
        let content = makeContent()
        content.setUp(visible: false)
        #expect(source.calls == [.start(valid, paused: true)])
        #expect(content.status == .paused)
        content.tearDown()
    }

    @Test func hideAndShowPauseAndResume() {
        let content = makeContent()
        content.setUp(visible: true)
        content.setVisible(false)
        content.setVisible(true)
        #expect(source.calls == [.start(valid, paused: false), .setPaused(true), .setPaused(false)])
        #expect(content.status == .starting)
        content.tearDown()
    }

    @Test func tearDownStopsTheSource() {
        let content = makeContent()
        content.setUp(visible: true)
        content.tearDown()
        content.tearDown()
        #expect(source.calls.last == .stop)
        #expect(source.calls.filter { $0 == .stop }.count == 1)
    }

    @Test func aBatchAssignsRowsOnce() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.started)
        let changed = ObservedFlag()
        withObservationTracking { _ = content.rows } onChange: { changed.fired = true }
        source.send(.batch(entries: (0..<500).map { LogsFixtures.entry("\($0)") }, dropped: 0))
        #expect(changed.fired)
        #expect(content.rows.count == 500)
        // `rowsVersion` is bumped with every assignment of `rows`: one batch of 500 is one write.
        #expect(content.rowsVersion == 1)
        source.send(.batch(entries: [LogsFixtures.entry("x")], dropped: 0))
        #expect(content.rowsVersion == 2)
        content.tearDown()
    }

    @Test func droppedAddsASkippedRowAndToTheTotal() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 12))
        source.send(.batch(entries: [], dropped: 3))
        #expect(content.droppedTotal == 15)
        #expect(content.rows.map(\.kind) == [.skipped(12), .record(LogsFixtures.entry("a")), .skipped(3)])
        content.tearDown()
    }

    @Test func refusalShowsLogsOwnMessage() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.refused(message: "log: Bad predicate"))
        #expect(content.status == .refused("log: Bad predicate"))
        source.send(.ended(message: "log exited with status 0"))
        #expect(content.status == .ended("log exited with status 0"))
        content.tearDown()
    }

    @Test func emptyPredicateIsIdleAndRestartsNothing() {
        let content = makeContent(LogsStreamSettings(predicate: ""))
        #expect(content.status == .idle)
        content.setUp(visible: true)
        #expect(source.calls == [.start(LogsStreamSettings(predicate: ""), paused: true)])
        content.apply(LogsStreamSettings(predicate: "  "))
        #expect(content.status == .idle)
        #expect(!source.calls.contains(.setPaused(false)))
        content.tearDown()
    }

    @Test func invalidPredicateShowsTheValidationMessageAndRestartsNothing() {
        let content = makeContent()
        content.setUp(visible: true)
        let invalid = LogsStreamSettings(predicate: "eventMessage CONTAINS \"x\"", level: .debug)
        content.apply(invalid)
        guard case .invalid(let message) = content.status else {
            Issue.record("expected .invalid, got \(content.status)")
            return
        }
        #expect(message.contains("debug"))
        #expect(source.calls == [.start(valid, paused: false), .setPaused(true), .restart(invalid)])
        content.tearDown()
    }

    @Test func applyRestartsTheSourceWithTheNewSettings() {
        let content = makeContent(LogsStreamSettings(predicate: ""))
        content.setUp(visible: true)
        content.apply(valid)
        #expect(content.settings == valid)
        #expect(content.status == .starting)
        #expect(source.calls == [.start(LogsStreamSettings(predicate: ""), paused: true), .restart(valid), .setPaused(false)])
        let next = LogsStreamSettings(predicate: "process == \"x\"")
        content.apply(next)
        #expect(source.calls.last == .restart(next))
        content.restart()
        #expect(source.calls.last == .restart(next))
        content.tearDown()
    }

    @Test func resumeAfterRowsAddsAGapRow() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.started)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 0))
        content.setVisible(false)
        content.setVisible(true)
        source.send(.started)
        #expect(content.rows.last?.kind == .gap)
        #expect(content.status == .streaming)
        source.send(.started)
        #expect(content.rows.filter { $0.kind == .gap }.count == 1)
        content.tearDown()
    }

    @Test func aBatchBeforeStartedAfterResumeFollowsTheGapRow() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.started)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 0))
        content.setVisible(false)
        content.setVisible(true)
        source.send(.batch(entries: [LogsFixtures.entry("b")], dropped: 0))
        source.send(.started)
        #expect(content.rows.map(\.kind) == [.record(LogsFixtures.entry("a")), .gap, .record(LogsFixtures.entry("b"))])
        content.tearDown()
    }

    @Test func aLaunchFailureStaysRefusedAfterSetUpAndAfterAHideAndShow() {
        let launcher = FakeLogsLauncher()
        launcher.failsToLaunch = true
        let content = LogsPaneContent(settings: valid, source: LocalLogsSource(launcher: launcher, clock: TestClock()))
        content.setUp(visible: true)
        guard case .refused(let message) = content.status else {
            Issue.record("expected .refused after setUp, got \(content.status)")
            content.tearDown()
            return
        }
        #expect(message.hasPrefix("Couldn't run log"))
        content.setVisible(false)
        content.setVisible(true)
        guard case .refused = content.status else {
            Issue.record("expected .refused after a hide and show, got \(content.status)")
            content.tearDown()
            return
        }
        content.tearDown()
    }

    @Test func eventsWhileHiddenAreIgnored() {
        let content = makeContent()
        content.setUp(visible: true)
        content.setVisible(false)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 0))
        #expect(content.rows.isEmpty)
        content.tearDown()
    }

    @Test func localPresetsNameBatty() {
        let predicates = makeContent().presets.map(\.predicate)
        #expect(predicates == ["subsystem == \"\(Logging.subsystem)\"", "processIdentifier == \(getpid())"])
    }

    @Test func remotePresetsNameBelfry() {
        let content = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: FakeRemoteData(), capabilities: { _ in nil })
        #expect(content.presets.map(\.predicate) == ["subsystem == \"co.sstools.Belfry\"", "subsystem == \"co.sstools.Belfry.beta\""])
        for predicate in content.presets.map(\.predicate) {
            #expect(LogsQueryValidation.error(for: LogsStreamSettings(predicate: predicate, level: .debug)) == nil)
        }
    }

    @Test func remoteContentReportsServerAndStatus() {
        let data = FakeRemoteData()
        let content = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: data, capabilities: { _ in ["logs/1+macos"] })
        #expect(content.server == RemoteDataFixtures.server)
        #expect(content.remoteStatus == nil)
        content.setUp(visible: true)
        #expect(content.remoteStatus == .connecting)
        #expect(data.subscribes(service: "logs").map(\.open) == [RemoteLogsSource.open(valid)])
        data.subscription(service: "logs")?.send(.opened(DataOpened(service: "logs", version: 1, dialect: "macos")))
        #expect(content.remoteStatus == .live)
        #expect(content.status == .streaming)
        content.tearDown()
        #expect(makeContent().server == nil)
    }

    @Test func remoteStatusIsNotRewrittenWhenEqual() {
        let data = FakeRemoteData()
        let content = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: data, capabilities: { _ in nil })
        content.setUp(visible: true)
        let subscription = data.subscription(service: "logs")
        subscription?.send(.opened(DataOpened(service: "logs", version: 1, dialect: "macos")))
        let changed = ObservedFlag()
        withObservationTracking { _ = content.remoteStatus } onChange: { changed.fired = true }
        subscription?.send(.opened(DataOpened(service: "logs", version: 1, dialect: "macos")))
        #expect(!changed.fired)
        content.tearDown()
    }

    @Test func hidingAndShowingTheRemotePaneSendsPauseThenResume() {
        let data = FakeRemoteData()
        let content = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: data, capabilities: { _ in nil })
        content.setUp(visible: true)
        let subscription = data.subscription(service: "logs")
        subscription?.send(.opened(DataOpened(service: "logs", version: 1, dialect: "macos")))
        content.setVisible(false)
        #expect(content.status == .paused)
        content.setVisible(true)
        #expect(subscription?.pausedValues == [true, false])
        #expect(content.status == .streaming)
        content.tearDown()
        #expect(subscription?.cancelCount == 1)
    }

    @Test func reconnectedAddsOneDisconnectedRowBeforeTheNextRows() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.started)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 0))
        source.send(.reconnected)
        source.send(.started)
        source.send(.batch(entries: [LogsFixtures.entry("b")], dropped: 0))
        source.send(.started)
        #expect(content.rows.map(\.kind) == [.record(LogsFixtures.entry("a")), .disconnected, .record(LogsFixtures.entry("b"))])
        content.tearDown()
    }

    @Test func reconnectedWithNoRowsAddsNothing() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.reconnected)
        source.send(.started)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 0))
        #expect(content.rows.map(\.kind) == [.record(LogsFixtures.entry("a"))])
        content.tearDown()
    }

    @Test func droppedFromARemoteBatchAddsToTheTotal() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 3))
        source.send(.batch(entries: [], dropped: 5))
        #expect(content.droppedTotal == 8)
        #expect(content.rows.map(\.kind) == [.skipped(3), .record(LogsFixtures.entry("a")), .skipped(5)])
        content.tearDown()
    }

    @Test func presetsNameThisAppsSubsystemAndProcess() {
        let predicates = LogsPaneContent.localPresets.map(\.predicate)
        #expect(predicates == ["subsystem == \"\(Logging.subsystem)\"", "processIdentifier == \(getpid())"])
        for predicate in predicates {
            #expect(LogsQueryValidation.error(for: LogsStreamSettings(predicate: predicate, level: .debug)) == nil)
        }
    }

    @Test func clearEmptiesTheRowsAndTheTotal() {
        let content = makeContent()
        content.setUp(visible: true)
        source.send(.batch(entries: [LogsFixtures.entry("a")], dropped: 4))
        content.clear()
        #expect(content.rows.isEmpty)
        #expect(content.droppedTotal == 0)
        source.send(.batch(entries: [LogsFixtures.entry("b")], dropped: 0))
        #expect(content.rows.count == 1)
        content.tearDown()
    }

    @Test func makeContentBuildsAnIdleLogsPane() throws {
        let content = try #require(PaneRuntime.makeContent(for: .logs) as? LogsPaneContent)
        #expect(content.status == .idle)
        #expect(content.settings.predicate.isEmpty)
    }
}
