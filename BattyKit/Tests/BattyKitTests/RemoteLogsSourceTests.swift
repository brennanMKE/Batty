// RemoteLogsSourceTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct RemoteLogsSourceTests {
    let data = FakeRemoteData()
    let settings = LogsStreamSettings(predicate: "subsystem == \"co.sstools.Belfry.beta\"", level: .info)
    private let server = RemoteDataFixtures.server
    private var cameron: String { server.name }

    /// The two messages Belfry's `DataHub.admit` refuses with past each `logs/1` limit.
    static let deviceLimitMessage = "at most 2 logs/1 subscriptions per device; close one first"
    static let serverLimitMessage = "the server runs at most 4 distinct logs/1 streams at once; subscribe to one already running or wait for one to close"

    private final class Recorder {
        var events: [LogsSourceEvent] = []
        var statuses: [RemoteViewStatus] = []
    }

    private func make(capabilities: [String]? = ["host/1", "logs/1+macos"], now: @escaping () -> Date = Date.init)
        -> (RemoteLogsSource, Recorder) {
        let recorder = Recorder()
        let source = RemoteLogsSource(server: server, data: data, capabilities: { _ in capabilities }, now: now)
        source.onStatus = { recorder.statuses.append($0) }
        return (source, recorder)
    }

    private func start(_ source: RemoteLogsSource, _ recorder: Recorder, paused: Bool = false,
                       settings: LogsStreamSettings? = nil) {
        source.start(settings: settings ?? self.settings, paused: paused) { recorder.events.append($0) }
    }

    private var subscription: FakeRemoteSubscription { data.subscription(service: "logs")! }

    private static func record(_ message: String, level: LogLevel = .info, micros: Int64 = 1_850_000_000_000_000,
                               truncated: Bool? = nil) -> LogRecord {
        LogRecord(time: LogTime(microsecondsSince1970: micros), level: level, subsystem: "co.sstools.Belfry.beta",
                  category: "data", process: "belfry-host", pid: 77, message: message, messageTruncated: truncated)
    }

    private static func batch(_ records: [LogRecord], dropped: UInt64 = 0) throws -> Data {
        try BelfryJSON.encoder().encode(LogBatch(dropped: dropped, records: records))
    }

    private static let opened = RemoteDataEvent.opened(DataOpened(service: "logs", version: 1, dialect: "macos"))

    private func refusal(_ code: DataErrorCode, _ message: String? = nil, reason: String? = nil) -> RemoteDataEvent {
        .ended(RemoteTerminalError(dataEnded: .refused(DataError(code: code, message: message, reason: reason)), serverName: cameron))
    }

    private func endedEvent(_ reason: DataEndReason, _ message: String? = nil) -> RemoteDataEvent {
        .ended(RemoteTerminalError(dataEnded: .ended(DataEnded(reason: reason, message: message)), serverName: cameron))
    }

    private func stoppedMessage(_ recorder: Recorder) -> String? {
        guard case .stopped(let error)? = recorder.statuses.last else { return nil }
        return error.message
    }

    // MARK: Open

    @Test func openIsByteStableForEqualSettings() throws {
        let a = RemoteLogsSource.open(settings)
        #expect(a == RemoteLogsSource.open(LogsStreamSettings(predicate: settings.predicate, level: .info)))
        #expect(a.service == "logs")
        #expect(a.topic == LogsService.Topic.stream)
        let params = try #require(a.params).decode(LogStreamParams.self)
        #expect(params.query == .predicate(settings.predicate))
        #expect(params.level == .info)
        let plain = try #require(RemoteLogsSource.open(LogsStreamSettings(predicate: "x")).params).decode(LogStreamParams.self)
        #expect(plain.level == nil)
        #expect(RemoteLogsSource.open(LogsStreamSettings(predicate: "x", level: .default))
            == RemoteLogsSource.open(LogsStreamSettings(predicate: "x")))
    }

    // MARK: Start, pause, restart, stop

    @Test func startUnpausedSubscribesTheStreamTopic() {
        let (source, recorder) = make()
        start(source, recorder)
        #expect(data.subscribes == [.init(server: server, open: RemoteLogsSource.open(settings), paused: false)])
        #expect(recorder.statuses == [.connecting])
        #expect(recorder.events.isEmpty)
        source.stop()
    }

    @Test func startPausedSubscribesPausedAndDeliversNothing() {
        let (source, recorder) = make()
        start(source, recorder, paused: true)
        #expect(data.subscribes.map(\.paused) == [true])
        subscription.send(Self.opened)
        #expect(recorder.events.isEmpty)
        source.stop()
    }

    @Test func openedDeliversStartedAndLive() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        #expect(recorder.events == [.started])
        #expect(recorder.statuses == [.connecting, .live])
        source.stop()
    }

    @Test func pauseAndResumeSendTheRightMessages() throws {
        let (source, recorder) = make()
        start(source, recorder)
        let subscription = subscription
        subscription.send(Self.opened)
        source.setPaused(true)
        source.setPaused(true)
        subscription.send(.events(seq: 1, json: try Self.batch([Self.record("hidden")]), droppedHere: 0))
        #expect(recorder.events == [.started])
        source.setPaused(false)
        source.setPaused(false)
        #expect(subscription.pausedValues == [true, false])
        #expect(recorder.events == [.started, .started])
        #expect(data.subscribes.count == 1)
        source.stop()
    }

    @Test func resumeBeforeOpenedWaitsForOpened() {
        let (source, recorder) = make()
        start(source, recorder, paused: true)
        source.setPaused(false)
        #expect(recorder.events.isEmpty)
        subscription.send(Self.opened)
        #expect(recorder.events == [.started])
        source.stop()
    }

    @Test func restartCancelsAndResubscribesWithNewParams() {
        let (source, recorder) = make()
        start(source, recorder)
        let first = subscription
        first.send(Self.opened)
        let next = LogsStreamSettings(predicate: "process == \"belfry-host\"", level: .debug)
        source.restart(settings: next)
        #expect(first.cancelCount == 1)
        #expect(data.subscribes.map(\.open) == [RemoteLogsSource.open(settings), RemoteLogsSource.open(next)])
        first.send(.events(seq: 1, json: Data(), droppedHere: 0))
        #expect(recorder.events == [.started])
        source.stop()
    }

    @Test func restartWhilePausedOnlyStores() {
        let (source, recorder) = make()
        start(source, recorder)
        let first = subscription
        source.setPaused(true)
        let next = LogsStreamSettings(predicate: "process == \"belfry-host\"")
        source.restart(settings: next)
        #expect(data.subscribes.count == 1)
        #expect(first.cancelCount == 1)
        source.setPaused(false)
        #expect(data.subscribes.map(\.open) == [RemoteLogsSource.open(settings), RemoteLogsSource.open(next)])
        #expect(data.subscribes.last?.paused == false)
        source.stop()
    }

    @Test func stopCancelsAndDeliversNothingAfter() throws {
        let (source, recorder) = make()
        start(source, recorder)
        let subscription = subscription
        source.stop()
        source.stop()
        #expect(subscription.cancelCount == 1)
        source.handle(Self.opened)
        source.handle(.events(seq: 1, json: try Self.batch([Self.record("late")]), droppedHere: 0))
        #expect(recorder.events.isEmpty)
        #expect(recorder.statuses == [.connecting])
    }

    @Test func invalidSettingsAreRefusedLocallyWithoutSubscribing() {
        let (source, recorder) = make()
        start(source, recorder, settings: LogsStreamSettings(predicate: "x", level: .debug))
        #expect(data.subscribes.isEmpty)
        guard case .refused? = recorder.events.last else {
            Issue.record("expected a refusal, got \(recorder.events)")
            return
        }
    }

    // MARK: Batches

    @Test func eventsMapRecordsToEntriesOldestFirst() throws {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        let first = Self.record("first", level: .info, micros: 1_850_000_000_000_000)
        let second = Self.record("second", level: LogLevel(rawValue: "Notice"), micros: 1_850_000_000_500_000, truncated: true)
        subscription.send(.events(seq: 1, json: try Self.batch([first, second]), droppedHere: 0))
        let expected = [
            LogsEntry(time: Date(timeIntervalSince1970: 1_850_000_000), level: "info", subsystem: "co.sstools.Belfry.beta",
                      category: "data", process: "belfry-host", pid: 77, message: "first", messageTruncated: false),
            LogsEntry(time: Date(timeIntervalSince1970: 1_850_000_000.5), level: "notice", subsystem: "co.sstools.Belfry.beta",
                      category: "data", process: "belfry-host", pid: 77, message: "second", messageTruncated: true),
        ]
        #expect(recorder.events == [.started, .batch(entries: expected, dropped: 0)])
        source.stop()
    }

    @Test func droppedAddsServerAndGatewayCounts() throws {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(.events(seq: 1, json: try Self.batch([Self.record("a")], dropped: 3), droppedHere: 2))
        guard case .batch(_, let dropped)? = recorder.events.last else {
            Issue.record("no batch")
            return
        }
        #expect(dropped == 5)
        subscription.send(.events(seq: 2, json: try Self.batch([], dropped: .max), droppedHere: 2))
        #expect(recorder.events.last == .batch(entries: [], dropped: .max))
        source.stop()
    }

    @Test func firstBatchAfterResumeWithOnlyADroppedCountStillDelivers() throws {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        source.setPaused(true)
        source.setPaused(false)
        subscription.send(.events(seq: 1, json: try Self.batch([], dropped: 42), droppedHere: 0))
        #expect(recorder.events == [.started, .started, .batch(entries: [], dropped: 42)])
        subscription.send(.events(seq: 2, json: try Self.batch([]), droppedHere: 0))
        #expect(recorder.events.count == 3)
        source.stop()
    }

    @Test func staleSeqIsIgnoredAndOpenedResetsIt() throws {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(.events(seq: 5, json: try Self.batch([Self.record("a")]), droppedHere: 0))
        subscription.send(.events(seq: 5, json: try Self.batch([Self.record("again")]), droppedHere: 0))
        subscription.send(.events(seq: 4, json: try Self.batch([Self.record("older")]), droppedHere: 0))
        #expect(recorder.events.count == 2)
        subscription.send(Self.opened)
        subscription.send(.events(seq: 1, json: try Self.batch([Self.record("after reopen")]), droppedHere: 0))
        guard case .batch(let entries, _)? = recorder.events.last else {
            Issue.record("no batch")
            return
        }
        #expect(entries.map(\.message) == ["after reopen"])
        source.stop()
    }

    @Test func undecodableBatchDeliversNothing() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(.events(seq: 1, json: Data("{\"records\":7}".utf8), droppedHere: 3))
        #expect(recorder.events == [.started])
        source.stop()
    }

    // MARK: Offer

    @Test func missingCapabilityShowsNotOfferedWithoutSubscribing() {
        let (source, recorder) = make(capabilities: ["host/1"])
        start(source, recorder)
        #expect(data.subscribes.isEmpty)
        #expect(stoppedMessage(recorder) == RemoteLogsText.notOffered(server: cameron))
        source.stop()
    }

    @Test func featureOnlyCapabilitiesAreNotOffered() {
        #expect(RemoteLogsSource.offer(["stream.ifUncontrolled"]) == .notOffered)
        let (source, recorder) = make(capabilities: ["stream.ifUncontrolled"])
        start(source, recorder)
        #expect(data.subscribes.isEmpty)
        #expect(stoppedMessage(recorder) == RemoteLogsText.notOffered(server: cameron))
        source.stop()
    }

    @Test func featureEntriesBeforeLogsStillOfferMacOS() {
        #expect(RemoteLogsSource.offer(["stream.ifUncontrolled", "logs/1+macos"]) == .macOS)
    }

    @Test func otherDialectShowsDoesntServeWithoutSubscribing() {
        let (source, recorder) = make(capabilities: ["host/1", "logs/1+journald"])
        start(source, recorder)
        #expect(data.subscribes.isEmpty)
        #expect(stoppedMessage(recorder) == RemoteLogsText.otherDialect(server: cameron, dialect: "journald"))
        #expect(stoppedMessage(recorder)?.contains("doesn't serve this view") == true)
        source.stop()
    }

    @Test func unknownCapabilitiesStillSubscribe() {
        let (source, recorder) = make(capabilities: nil)
        start(source, recorder)
        #expect(data.subscribes.count == 1)
        source.stop()
    }

    @Test func macOSCapabilitySubscribes() {
        #expect(RemoteLogsSource.offer(["logs/1+macos"]) == .macOS)
        #expect(RemoteLogsSource.offer(["logs/2+macos"]) == .notOffered)
        #expect(RemoteLogsSource.offer([]) == .notOffered)
        #expect(RemoteLogsSource.offer(nil) == .unknown)
        let (source, recorder) = make(capabilities: ["logs/1+macos"])
        start(source, recorder)
        #expect(data.subscribes.count == 1)
        source.stop()
    }

    // MARK: Refusals and ends

    @Test func badParamsRefusalCarriesLogsMessage() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.badParams, "log: Bad predicate (subsystem ==)"))
        #expect(recorder.events == [.refused(message: "log: Bad predicate (subsystem ==)")])
        #expect(recorder.statuses.last == .live)
        source.stop()
    }

    @Test func deviceLimitRefusalNamesTwoViews() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.limit, "any text", reason: DataErrorReason.perDevice))
        #expect(recorder.events == [.refused(message: RemoteLogsText.deviceLimit(server: cameron))])
        #expect(RemoteLogsText.deviceLimit(server: cameron).contains("to 2 views"))
        source.stop()
    }

    @Test func serverLimitRefusalNamesFourQueries() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.limit, "any text", reason: DataErrorReason.perHost))
        #expect(recorder.events == [.refused(message: RemoteLogsText.serverLimit(server: cameron))])
        #expect(RemoteLogsText.serverLimit(server: cameron).contains("for 4 different queries"))
        source.stop()
    }

    @Test func limitWithoutAReasonFallsBackToTheMessageText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.limit, Self.deviceLimitMessage))
        #expect(recorder.events == [.refused(message: RemoteLogsText.deviceLimit(server: cameron))])
        #expect(RemoteLogsText.limit(reason: nil, serverMessage: Self.serverLimitMessage, server: cameron)
            == RemoteLogsText.serverLimit(server: cameron))
        source.stop()
    }

    @Test func unknownLimitReasonUsesGenericText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.limit, Self.deviceLimitMessage, reason: DataErrorReason.operationBudget))
        #expect(recorder.events == [.refused(message: RemoteLogsText.genericLimit(server: cameron))])
        #expect(RemoteLogsText.limit(reason: "somethingNew", serverMessage: Self.serverLimitMessage, server: cameron)
            == RemoteLogsText.genericLimit(server: cameron))
        source.stop()
    }

    @Test func otherLimitRefusalUsesGenericText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.limit, "too many operations"))
        #expect(recorder.events == [.refused(message: RemoteLogsText.genericLimit(server: cameron))])
        #expect(RemoteLogsText.limit(reason: nil, serverMessage: nil, server: cameron) == RemoteLogsText.genericLimit(server: cameron))
        source.stop()
    }

    @Test func timedOutBeforeOpenedIsRefusedWithTenSeconds() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.timedOut))
        #expect(recorder.events == [.refused(message: RemoteLogsText.timedOut(server: cameron))])
        #expect(RemoteLogsText.timedOut(server: cameron).contains("10 seconds"))
        source.stop()
    }

    @Test func endedFailedAfterOpenedIsEndedWithServerMessage() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(endedEvent(.failed, "log exited with status 1"))
        #expect(recorder.events == [.started, .ended(message: "On cameron: log exited with status 1")])
        source.stop()
    }

    @Test func failedRefusalBeforeOpenedIsRefusedWithServerMessage() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.failed, "couldn't run /usr/bin/log"))
        #expect(recorder.events == [.refused(message: "On cameron: couldn't run /usr/bin/log")])
        source.stop()
    }

    @Test func notPermittedRefusalStopsWithThePermissionText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.notPermitted))
        #expect(stoppedMessage(recorder) == RemoteLogsText.notPermitted(server: cameron))
        guard case .stopped(let error)? = recorder.statuses.last else { return }
        #expect(error.kind == .notPermitted)
        #expect(error.category == .notPermitted)
        #expect(recorder.events.isEmpty)
        source.stop()
    }

    @Test func notPermittedStopsThenStartsOnOpened() {
        let (source, recorder) = make()
        start(source, recorder)
        let error = RemoteTerminalError(dataEnded: .refused(DataError(code: .notPermitted, message: "this device may not use logs/1")),
                                        serverName: cameron)
        subscription.send(.notPermitted(error))
        #expect(stoppedMessage(recorder) == RemoteLogsText.notPermitted(server: cameron))
        #expect(subscription.cancelCount == 0)
        #expect(recorder.events.isEmpty)
        subscription.send(Self.opened)
        #expect(recorder.statuses.last == .live)
        #expect(recorder.events == [.started])
        source.stop()
    }

    @Test func permissionRemovedStopsWithThePermissionText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(endedEvent(.permissionRemoved))
        #expect(stoppedMessage(recorder) == RemoteLogsText.notPermitted(server: cameron))
        source.stop()
    }

    @Test func policyDisconnectIsNotShownAsTheLogsPermissionText() {
        let (source, recorder) = make()
        start(source, recorder)
        let error = RemoteTerminalError(dataEnded: .disconnected(.policy(reason: "not paired")), serverName: cameron)
        #expect(error.kind == .notPermitted)
        subscription.send(.ended(error))
        #expect(stoppedMessage(recorder) == error.message)
        #expect(stoppedMessage(recorder) != RemoteLogsText.notPermitted(server: cameron))
        source.stop()
    }

    @Test func needsPermissionOnServerIsNotShownAsTheLogsPermissionText() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(refusal(.needsPermissionOnServer))
        #expect(stoppedMessage(recorder) == RemoteViewStatusText.needsPermission(server: cameron))
        source.stop()
    }

    @Test func unknownServiceStopsAsNotOffered() {
        let (source, recorder) = make(capabilities: nil)
        start(source, recorder)
        subscription.send(refusal(.unknownService))
        #expect(stoppedMessage(recorder) == RemoteLogsText.notOffered(server: cameron))
        source.stop()
    }

    @Test func unsupportedDialectStopsAsDoesntServe() {
        let (source, recorder) = make(capabilities: nil)
        start(source, recorder)
        subscription.send(refusal(.unsupportedDialect, "unknown dialect macos"))
        #expect(stoppedMessage(recorder) == RemoteLogsText.otherDialect(server: cameron, dialect: nil))
        source.stop()
    }

    @Test func endedWhileHiddenResubscribesOnResume() {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        source.setPaused(true)
        subscription.send(endedEvent(.failed, "log exited with status 1"))
        source.setPaused(false)
        #expect(data.subscribes.count == 2)
        #expect(data.subscribes.last?.paused == false)
        source.stop()
    }

    // MARK: Connection

    @Test func interruptedThenOpenedDeliversReconnectedBeforeStarted() throws {
        let (source, recorder) = make()
        start(source, recorder)
        subscription.send(Self.opened)
        subscription.send(.interrupted(RemoteDataFixtures.error(.unreachable), attempt: 1, retrying: true))
        subscription.send(Self.opened)
        #expect(recorder.events == [.started, .reconnected, .started])
        subscription.send(Self.opened)
        #expect(recorder.events == [.started, .reconnected, .started, .started])
        source.stop()
    }

    @Test func interruptedReportsLastUpdated() throws {
        let at = Date(timeIntervalSince1970: 1_850_000_123)
        let (source, recorder) = make(now: { at })
        start(source, recorder)
        subscription.send(Self.opened)
        let error = RemoteDataFixtures.error(.unreachable)
        subscription.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: nil))
        subscription.send(Self.opened)
        subscription.send(.events(seq: 1, json: try Self.batch([Self.record("a")]), droppedHere: 0))
        subscription.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(recorder.statuses.last == .interrupted(error, lastUpdated: at))
        source.stop()
    }

    @Test func gateClosedReportsGateOff() {
        data.gateOpen = false
        let (source, recorder) = make()
        start(source, recorder)
        #expect(recorder.statuses == [.gateOff])
        #expect(data.subscribes.isEmpty)
        source.stop()
    }
}
