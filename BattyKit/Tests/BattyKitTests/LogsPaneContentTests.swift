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

    // As the real sources do, pausing, restarting and stopping cancel a history load.
    func setPaused(_ paused: Bool) {
        calls.append(.setPaused(paused))
        if paused { onHistory = nil }
    }

    func restart(settings: LogsStreamSettings) {
        calls.append(.restart(settings))
        onHistory = nil
    }

    func stop() {
        calls.append(.stop)
        onHistory = nil
    }

    func send(_ event: LogsSourceEvent) { onEvent?(event) }

    /// History calls, kept apart from `calls` so stream assertions stay as they were.
    var historyUnavailableReason: String?
    private(set) var historyRequests: [LogsHistoryRequest] = []
    private(set) var cancelHistoryCount = 0
    private var onHistory: (@MainActor (LogsHistoryResult) -> Void)?

    /// The latest load's callback, kept even after a cancel, to show the content ignores a stray one.
    private(set) var lastOnHistory: (@MainActor (LogsHistoryResult) -> Void)?

    func showHistory(_ request: LogsHistoryRequest, onResult: @escaping @MainActor (LogsHistoryResult) -> Void) {
        historyRequests.append(request)
        onHistory = onResult
        lastOnHistory = onResult
    }

    func cancelHistory() {
        cancelHistoryCount += 1
        onHistory = nil
    }

    /// Answers the latest history load, as the source would.
    func deliverHistory(_ result: LogsHistoryResult) {
        let onResult = onHistory
        onHistory = nil
        onResult?(result)
    }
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

    // MARK: History

    private static let t0: TimeInterval = 1_850_000_000
    private static let now = Date(timeIntervalSince1970: t0 + 10_000)

    private static func at(_ seconds: TimeInterval, _ message: String? = nil) -> LogsEntry {
        LogsEntry(time: Date(timeIntervalSince1970: t0 + seconds), level: "info", process: "example", pid: 1,
                  message: message ?? "m\(seconds)")
    }

    private static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: t0 + seconds)
    }

    private static let window = LogsHistory.windowInterval

    /// A visible, streaming Pane holding `entries`.
    private func streamingContent(_ entries: [LogsEntry] = [at(1_000, "live")], server: RemoteServerRef? = nil) -> LogsPaneContent {
        let content = LogsPaneContent(settings: valid, source: source, server: server, now: { Self.now })
        content.setUp(visible: true)
        source.send(.started)
        if !entries.isEmpty { source.send(.batch(entries: entries, dropped: 0)) }
        return content
    }

    private static func messages(_ content: LogsPaneContent) -> [String] {
        content.rows.map { row in
            switch row.kind {
            case .record(let entry): entry.message
            case .gap: "gap"
            case .disconnected: "disconnected"
            case .skipped(let count): "skipped \(count)"
            }
        }
    }

    @Test func loadEarlierAsksForTheTopWindowAndStopsFollowing() {
        let content = streamingContent()
        content.loadHistory(.top)
        #expect(source.historyRequests == [LogsHistoryRequest(settings: valid, since: Self.date(1_000 - Self.window),
                                                              until: Self.date(1_000))])
        #expect(!content.isFollowing)
        #expect(content.historyStatus == .loading)
        #expect(content.isLoadingHistory)
        content.tearDown()
    }

    @Test func loadEarlierMergesAboveTheOldestRowAndPublishesOnce() {
        let content = streamingContent()
        content.loadHistory(.top)
        let version = content.rowsVersion
        source.deliverHistory(.records([Self.at(900, "a"), Self.at(950, "b")], olderLeftOut: 0))
        #expect(Self.messages(content) == ["a", "b", "live"])
        #expect(content.rowsVersion == version + 1)
        #expect(content.historyStatus == .loaded(count: 2, olderLeftOut: 0, markerFilled: nil))
        content.tearDown()
    }

    @Test func loadEarlierSetsTheScrollTargetToTheFirstInsertedRow() {
        let content = streamingContent()
        content.loadHistory(.top)
        let version = content.historyScrollVersion
        source.deliverHistory(.records([Self.at(900, "a"), Self.at(950, "b")], olderLeftOut: 0))
        #expect(content.historyScrollVersion == version + 1)
        #expect(content.historyScrollTarget == content.rows.first?.id)
        content.tearDown()
    }

    @Test func loadEarlierWithNothingFoundAdvancesTheReach() {
        let content = streamingContent()
        content.loadHistory(.top)
        source.deliverHistory(.records([], olderLeftOut: 0))
        #expect(content.historyStatus == .nothingEarlier)
        content.loadHistory(.top)
        #expect(source.historyRequests.last == LogsHistoryRequest(settings: valid, since: Self.date(1_000 - 2 * Self.window),
                                                                  until: Self.date(1_000 - Self.window)))
        content.tearDown()
    }

    @Test func loadEarlierFollowsUpWhenOlderRecordsWereLeftOut() {
        let content = streamingContent()
        content.loadHistory(.top)
        let since = Self.date(1_000 - Self.window)
        source.deliverHistory(.records([Self.at(900, "a"), Self.at(950, "b")], olderLeftOut: 7))
        #expect(source.historyRequests.count == 2)
        #expect(source.historyRequests.last == LogsHistoryRequest(settings: valid, since: since, until: Self.date(900)))
        #expect(content.historyStatus == .loading)
        source.deliverHistory(.records([Self.at(500, "c")], olderLeftOut: 0))
        #expect(Self.messages(content) == ["c", "a", "b", "live"])
        #expect(content.historyStatus == .loaded(count: 3, olderLeftOut: 0, markerFilled: nil))
        #expect(content.historyScrollTarget == content.rows.first?.id)
        content.tearDown()
    }

    @Test func loadEarlierStopsFollowingUpAfterTheMostPages() {
        let content = streamingContent()
        content.loadHistory(.top)
        for page in 0..<LogsHistory.maxPagesPerLoad {
            let time = 900 - Double(page) * 10
            source.deliverHistory(.records([Self.at(time, "p\(page)")], olderLeftOut: 3))
        }
        #expect(source.historyRequests.count == LogsHistory.maxPagesPerLoad)
        #expect(content.historyStatus == .loaded(count: LogsHistory.maxPagesPerLoad, olderLeftOut: 3, markerFilled: nil))
        content.tearDown()
    }

    @Test func loadEarlierHalvesTheWindowOnTooLargeAndTimedOut() {
        let content = streamingContent()
        content.loadHistory(.top)
        let until = Self.date(1_000)
        source.deliverHistory(.refused(.tooLarge))
        #expect(source.historyRequests.last == LogsHistoryRequest(settings: valid, since: until.addingTimeInterval(-Self.window / 2),
                                                                  until: until))
        source.deliverHistory(.refused(.timedOut))
        #expect(source.historyRequests.last == LogsHistoryRequest(settings: valid, since: until.addingTimeInterval(-Self.window / 4),
                                                                  until: until))
        source.deliverHistory(.records([Self.at(900, "a")], olderLeftOut: 0))
        #expect(content.historyStatus == .loaded(count: 1, olderLeftOut: 0, markerFilled: nil))
        content.loadHistory(.top)
        #expect(source.historyRequests.last?.until == until.addingTimeInterval(-Self.window / 4))
        content.tearDown()
    }

    @Test func loadEarlierStopsHalvingAtTheMinimumWindow() {
        let content = streamingContent()
        content.loadHistory(.top)
        var requests = 1
        while true {
            source.deliverHistory(.refused(.tooLarge))
            guard source.historyRequests.count > requests else { break }
            requests = source.historyRequests.count
            let last = source.historyRequests[requests - 1]
            #expect(last.until.timeIntervalSince(last.since) >= LogsHistory.minimumWindowInterval)
        }
        #expect(requests == 4)
        #expect(content.historyStatus == .refused(.tooLarge))
        #expect(!content.isLoadingHistory)
        content.tearDown()
    }

    @Test func loadEarlierOnAFullPaneLoadsNothingAndSaysSo() {
        let content = streamingContent((0..<LogsRing.capacity).map { Self.at(Double($0)) })
        content.loadHistory(.top)
        #expect(source.historyRequests.isEmpty)
        #expect(content.historyStatus == .paneFull)
        #expect(content.isFollowing)
        content.tearDown()
    }

    @Test func loadBetweenFillsTheGapAndRemovesTheMarker() throws {
        let content = streamingContent([Self.at(10, "before")])
        content.setVisible(false)
        content.setVisible(true)
        source.send(.started)
        source.send(.batch(entries: [Self.at(50, "after")], dropped: 0))
        let marker = try #require(content.rows.first { $0.kind == .gap })
        content.loadHistory(.marker(id: marker.id))
        #expect(source.historyRequests == [LogsHistoryRequest(settings: valid, since: Self.date(10), until: Self.date(50))])
        source.deliverHistory(.records([Self.at(10, "before"), Self.at(20, "x"), Self.at(30, "y")], olderLeftOut: 0))
        #expect(Self.messages(content) == ["before", "x", "y", "after"])
        #expect(content.historyStatus == .loaded(count: 2, olderLeftOut: 0, markerFilled: true))
        content.tearDown()
    }

    @Test func loadBetweenAfterTheMarkerWasClearedChangesNothing() throws {
        let content = streamingContent([Self.at(10, "before")])
        content.setVisible(false)
        content.setVisible(true)
        source.send(.started)
        let marker = try #require(content.rows.first { $0.kind == .gap })
        content.loadHistory(.marker(id: marker.id))
        content.clear()
        source.deliverHistory(.records([Self.at(20, "x")], olderLeftOut: 0))
        #expect(content.rows.isEmpty)
        #expect(content.historyStatus == nil)
        content.loadHistory(.marker(id: marker.id))
        #expect(source.historyRequests.count == 1)
        content.tearDown()
    }

    @Test func refusalsSetTheHistoryStatus() {
        let refusals: [LogsHistoryRefusal] = [.busy, .badQuery("bad"), .failed("broke"), .otherLimit, .unavailable("off")]
        for refusal in refusals {
            let content = streamingContent()
            content.loadHistory(.top)
            source.deliverHistory(.refused(refusal))
            #expect(content.historyStatus == .refused(refusal))
            content.tearDown()
        }
    }

    @Test func olderLeftOutDoesNotTouchTheSkippedTotal() {
        let content = streamingContent()
        source.send(.batch(entries: [Self.at(1_001)], dropped: 6))
        #expect(content.droppedTotal == 6)
        content.loadHistory(.top)
        for page in 0..<LogsHistory.maxPagesPerLoad {
            source.deliverHistory(.records([Self.at(900 - Double(page))], olderLeftOut: 40))
        }
        #expect(content.droppedTotal == 6)
        content.tearDown()
    }

    @Test func hideCancelsAndClearsTheHistoryStatus() {
        let content = streamingContent()
        content.loadHistory(.top)
        content.setVisible(false)
        #expect(source.calls.last == .setPaused(true))
        #expect(content.historyStatus == nil)
        source.deliverHistory(.records([Self.at(900)], olderLeftOut: 0))
        #expect(Self.messages(content) == ["live"])
        content.tearDown()
    }

    @Test func applyAndRestartCancelAndResetTheReach() {
        let content = streamingContent([])
        content.loadHistory(.top)
        source.deliverHistory(.records([], olderLeftOut: 0))
        content.loadHistory(.top)
        content.apply(LogsStreamSettings(predicate: "subsystem == \"other\"", level: .info))
        #expect(content.historyStatus == nil)
        content.restart()
        source.send(.started)
        content.loadHistory(.top)
        #expect(source.historyRequests.last?.until == Self.now)
        content.tearDown()
    }

    @Test func clearCancelsHistory() {
        let content = streamingContent()
        content.loadHistory(.top)
        content.clear()
        #expect(source.cancelHistoryCount == 1)
        #expect(content.historyStatus == nil)
        #expect(!content.isLoadingHistory)
        content.tearDown()
    }

    @Test func aResultAfterTearDownIsIgnored() {
        let content = streamingContent()
        content.loadHistory(.top)
        content.tearDown()
        source.lastOnHistory?(.records([Self.at(900)], olderLeftOut: 0))
        #expect(Self.messages(content) == ["live"])
    }

    @Test func loadEarlierIsIgnoredWhileIdleOrInvalid() {
        for settings in [LogsStreamSettings(predicate: ""), LogsStreamSettings(predicate: "x", level: .debug)] {
            let content = LogsPaneContent(settings: settings, source: source, now: { Self.now })
            content.setUp(visible: true)
            content.loadHistory(.top)
            #expect(content.historyStatus == nil)
            content.tearDown()
        }
        #expect(source.historyRequests.isEmpty)
    }

    @Test func aSecondLoadWhileLoadingIsIgnored() {
        let content = streamingContent()
        content.loadHistory(.top)
        content.loadHistory(.top)
        #expect(source.historyRequests.count == 1)
        content.tearDown()
    }

    @Test func loadEarlierIsIgnoredWhenTheSourceCantLoadHistory() {
        source.historyUnavailableReason = "needs a newer Belfry"
        let content = streamingContent()
        #expect(content.historyUnavailableReason == "needs a newer Belfry")
        content.loadHistory(.top)
        #expect(source.historyRequests.isEmpty)
        #expect(content.isFollowing)
        content.tearDown()
    }

    @Test func remotePaneHistoryNeedsTheShowUntilCapability() {
        let without = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: FakeRemoteData(),
                                      capabilities: { _ in ["logs/1+macos"] })
        #expect(without.historyUnavailableReason == LogsHistoryText.needsNewerBelfry(server: RemoteDataFixtures.server.name))
        let with = LogsPaneContent(settings: valid, server: RemoteDataFixtures.server, data: FakeRemoteData(),
                                   capabilities: { _ in ["logs/1+macos", ServerCapability.logsShowUntil] })
        #expect(with.historyUnavailableReason == nil)
        #expect(LogsPaneContent(settings: valid).historyUnavailableReason == nil)
    }

    @Test func historyTextNamesTheServerOrThisMac() {
        #expect(LogsHistoryText.text(for: .refused(.busy), server: "cameron")
            == "cameron is already loading its log for 2 other requests. Try again when one finishes.")
        #expect(LogsHistoryText.text(for: .refused(.busy), server: nil)
            == "Batty is already loading this Mac's log for 2 Logs Panes. Try again when one finishes.")
        #expect(LogsHistoryText.text(for: .refused(.timedOut), server: "cameron")
            == "cameron's log took longer than 10 seconds. Narrow the predicate.")
        #expect(LogsHistoryText.text(for: .refused(.timedOut), server: nil)
            == "This Mac's log took longer than 10 seconds. Narrow the predicate.")
        #expect(LogsHistoryText.text(for: .refused(.tooLarge), server: "cameron").hasPrefix("cameron's log since then is more than 32"))
        #expect(LogsHistoryText.text(for: .refused(.tooLarge), server: nil).hasPrefix("This Mac's log for that time is more than 32"))
        #expect(LogsHistoryText.text(for: .refused(.badQuery("log: Bad predicate")), server: "cameron")
            == "On cameron: log: Bad predicate")
        #expect(LogsHistoryText.text(for: .refused(.badQuery("log: Bad predicate")), server: nil) == "log: Bad predicate")
        #expect(LogsHistoryText.text(for: .refused(.otherLimit), server: "cameron") == "cameron is busy. Try again in a moment.")
        #expect(LogsHistoryText.text(for: .nothingEarlier, server: nil) == "No earlier records in the 15 minutes before.")
        #expect(LogsHistoryText.text(for: .loaded(count: 3, olderLeftOut: 2, markerFilled: nil), server: nil)
            == "Loaded 3 earlier records. 2 older records weren't loaded.")
        #expect(LogsHistoryText.text(for: .loaded(count: 3, olderLeftOut: 2, markerFilled: false), server: nil)
            == "Loaded 3 records; earlier ones in between weren't loaded.")
        #expect(LogsHistoryText.text(for: .paneFull, server: nil).hasPrefix("This Pane already holds its "))
    }
}
