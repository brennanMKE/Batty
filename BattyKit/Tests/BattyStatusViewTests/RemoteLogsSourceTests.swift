// RemoteLogsSourceTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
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

    @Test func aSignInBringsTheStreamBack() {
        let (source, recorder) = make()
        defer { source.stop() }
        start(source, recorder)
        subscription.send(Self.opened)
        let needed = RemoteDataFixtures.error(.signInRequired)
        subscription.send(.needsUser(needed))
        #expect(recorder.statuses.last == .stopped(needed))
        subscription.send(Self.opened)
        #expect(recorder.statuses.last == .live)
        #expect(recorder.events == [.started, .reconnected, .started])
        #expect(data.subscriptions.count == 1)
    }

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

    // MARK: History

    private static let historyCapabilities = ["host/1", "logs/1+macos", ServerCapability.logsShowUntil]
    private static let since = Date(timeIntervalSince1970: 1_850_000_000)
    private static let until = Date(timeIntervalSince1970: 1_850_000_900)

    private func historyRequest(level: LogsQueryLevel = .info) -> LogsHistoryRequest {
        LogsHistoryRequest(settings: LogsStreamSettings(predicate: settings.predicate, level: level), since: Self.since,
                           until: Self.until)
    }

    /// A started, streaming source and a history load on it; returns the history subscription.
    private func startHistory(_ source: RemoteLogsSource, _ recorder: Recorder, request: LogsHistoryRequest? = nil,
                              into results: AsyncMailbox<LogsHistoryResult>) throws -> FakeRemoteSubscription {
        start(source, recorder)
        source.showHistory(request ?? historyRequest()) { results.put($0) }
        let history = try #require(data.subscriptions.last)
        try #require(history.open.topic == LogsService.Topic.history)
        return history
    }

    private func requestError(_ code: DataErrorCode, _ message: String? = nil, reason: String? = nil) -> RemoteTerminalError {
        RemoteTerminalError(dataEnded: .refused(DataError(code: code, message: message, reason: reason)), serverName: cameron)
    }

    /// Answers a held `show` with `result` and returns what the source delivered for it.
    private func answer(_ history: FakeRemoteSubscription, _ result: Result<JSONValue, RemoteTerminalError>,
                        results: AsyncMailbox<LogsHistoryResult>) async -> LogsHistoryResult? {
        #expect(await history.waitForHeldRequests(1))
        history.answerHeld(at: 0, with: result)
        return await results.next()
    }

    private func refusalFor(_ error: RemoteTerminalError) async throws -> LogsHistoryResult? {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        history.holdsRequests = true
        history.send(Self.opened)
        let result = await answer(history, .failure(error), results: results)
        source.stop()
        return result
    }

    @Test func historyOpensAHistoryChannelAndSendsShowAfterOpened() async throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        #expect(history.open == RemoteLogsSource.historyOpen())
        #expect(history.open.params == nil)
        #expect(history.requests.isEmpty)
        history.holdsRequests = true
        history.send(Self.opened)
        #expect(await history.waitForHeldRequests(1))
        let sent = try #require(history.requests.first)
        #expect(sent.name == LogsService.Request.show)
        let params = try #require(sent.params).decode(LogShowParams.self)
        #expect(params.query == .predicate(settings.predicate))
        #expect(params.since == LogTime(Self.since))
        #expect(params.until == LogTime(Self.until))
        #expect(params.limit == LogsService.maxShowLimit)
        #expect(params.level == .info)
        let plain = RemoteLogsSource.showParams(historyRequest(level: .default))
        #expect(plain.level == nil)
        source.stop()
    }

    @Test func historyAnswerIsDeliveredAndTheChannelCancelled() async throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        history.holdsRequests = true
        history.send(Self.opened)
        let batch = try JSONValue(encoding: LogBatch(dropped: 4, records: [Self.record("old", micros: 1_850_000_100_000_000)]))
        #expect(await answer(history, .success(batch), results: results) == .records([LogsEntry(Self.record("old", micros: 1_850_000_100_000_000))], olderLeftOut: 4))
        #expect(history.cancelCount == 1)
        source.stop()
    }

    @Test func historyShowBusyReasonIsBusy() async throws {
        let error = requestError(.limit, "the server runs at most 2 log history requests at once; try again when one finishes",
                                 reason: DataErrorReason.showBusy)
        #expect(try await refusalFor(error) == .refused(.busy))
    }

    @Test func historyShowTooLargeReasonIsTooLarge() async throws {
        let error = requestError(.limit, "x", reason: DataErrorReason.showTooLarge)
        #expect(try await refusalFor(error) == .refused(.tooLarge))
    }

    @Test func historyLimitWithoutAReasonFallsBackToTheMessage() {
        let busy = requestError(.limit, "the server runs at most 2 log history requests at once; try again when one finishes")
        let large = requestError(.limit, "the log since then is more than 32 MiB; ask with a later since or a narrower query")
        #expect(RemoteLogsSource.historyRefusal(busy) == .busy)
        #expect(RemoteLogsSource.historyRefusal(large) == .tooLarge)
        #expect(RemoteLogsSource.historyRefusal(requestError(.limit)) == .otherLimit)
    }

    @Test func historyOtherLimitReasonIsOtherLimit() {
        let error = requestError(.limit, "at most 2 logs/1 subscriptions per device", reason: DataErrorReason.perDevice)
        #expect(RemoteLogsSource.historyRefusal(error) == .otherLimit)
    }

    @Test func historyTimedOutBadParamsAndFailedMapToTheirRefusals() async throws {
        #expect(try await refusalFor(requestError(.timedOut, "log took longer than 10 s")) == .refused(.timedOut))
        #expect(RemoteLogsSource.historyRefusal(requestError(.badParams, "log: Bad predicate")) == .badQuery("log: Bad predicate"))
        #expect(RemoteLogsSource.historyRefusal(requestError(.failed, "the server can't run log (errno 2)"))
            == .failed("the server can't run log (errno 2)"))
    }

    @Test func historyCancelledErrorIsSilent() async throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        history.holdsRequests = true
        history.send(Self.opened)
        #expect(await history.waitForHeldRequests(1))
        #expect(RemoteLogsSource.historyRefusal(RemoteDataFixtures.error(.cancelled)) == nil)
        history.answerHeld(at: 0, with: .failure(RemoteDataFixtures.error(.cancelled)))
        // The ended event that follows a closed channel is what reports it, once.
        history.send(.ended(RemoteDataFixtures.error(.connectionFailed)))
        #expect(await results.next() == .refused(.unavailable("connection-failed message")))
        #expect(results.buffered.isEmpty)
        source.stop()
    }

    @Test func historyNotOfferedAndOtherDialectSubscribeNothing() {
        for capabilities in [["host/1"], ["host/1", "logs/1+journald", ServerCapability.logsShowUntil]] {
            let (source, recorder) = make(capabilities: capabilities)
            start(source, recorder)
            let before = data.subscribes.count
            let results = AsyncMailbox<LogsHistoryResult>()
            source.showHistory(historyRequest()) { results.put($0) }
            #expect(data.subscribes.count == before)
            #expect(source.historyUnavailableReason != nil)
            guard case .refused(.unavailable)? = results.buffered.first else {
                Issue.record("expected unavailable")
                return
            }
            source.stop()
        }
    }

    @Test func historyWithoutShowUntilIsUnavailableAndSendsNothing() {
        for capabilities: [String]? in [["host/1", "logs/1+macos"], nil] {
            let (source, recorder) = make(capabilities: capabilities)
            start(source, recorder)
            let before = data.subscribes.count
            let results = AsyncMailbox<LogsHistoryResult>()
            source.showHistory(historyRequest()) { results.put($0) }
            #expect(data.subscribes.count == before)
            #expect(source.historyUnavailableReason == LogsHistoryText.needsNewerBelfry(server: cameron))
            #expect(results.buffered == [.refused(.unavailable(LogsHistoryText.needsNewerBelfry(server: cameron)))])
            source.stop()
        }
    }

    @Test func historyWithShowUntilIsAvailable() {
        let (source, _) = make(capabilities: Self.historyCapabilities)
        #expect(source.historyUnavailableReason == nil)
    }

    @Test func historyWithTheGateClosedIsUnavailable() {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        start(source, recorder)
        data.gateOpen = false
        let results = AsyncMailbox<LogsHistoryResult>()
        source.showHistory(historyRequest()) { results.put($0) }
        #expect(results.buffered == [.refused(.unavailable(RemoteViewStatusText.gateOff(server: cameron)))])
        source.stop()
    }

    @Test func historyInterruptedBeforeTheAnswerIsUnavailable() throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        let error = RemoteDataFixtures.error(.connectionFailed)
        history.send(.interrupted(error, attempt: 1, retrying: true))
        #expect(results.buffered == [.refused(.unavailable(error.message))])
        #expect(history.cancelCount == 1)
        source.stop()
    }

    @Test func hideRestartAndStopCancelTheHistoryChannelAndDropALateAnswer() async throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        history.holdsRequests = true
        history.send(Self.opened)
        #expect(await history.waitForHeldRequests(1))
        source.setPaused(true)
        #expect(history.cancelCount == 1)
        history.answerHeld(at: 0, with: .success(try JSONValue(encoding: LogBatch(dropped: 0, records: [Self.record("late")]))))

        source.setPaused(false)
        source.showHistory(historyRequest()) { results.put($0) }
        let second = try #require(data.subscriptions.last)
        source.restart(settings: settings)
        #expect(second.cancelCount == 1)

        // A later load's answer is delivered after anything the cancelled ones queued.
        source.showHistory(historyRequest()) { results.put($0) }
        let third = try #require(data.subscriptions.last { $0.open.topic == LogsService.Topic.history })
        third.holdsRequests = true
        third.send(Self.opened)
        let empty = try JSONValue(encoding: LogBatch(dropped: 0, records: []))
        #expect(await answer(third, .success(empty), results: results) == .records([], olderLeftOut: 0))
        #expect(results.buffered.isEmpty)

        source.showHistory(historyRequest()) { results.put($0) }
        let fourth = try #require(data.subscriptions.last)
        source.stop()
        #expect(fourth.cancelCount == 1)
        #expect(results.buffered.isEmpty)
    }

    @Test func historyDoesNotUseTheStreamSubscription() async throws {
        let (source, recorder) = make(capabilities: Self.historyCapabilities)
        let results = AsyncMailbox<LogsHistoryResult>()
        let history = try startHistory(source, recorder, into: results)
        let stream = try #require(data.subscriptions.first { $0.open.topic == LogsService.Topic.stream })
        stream.send(Self.opened)
        history.holdsRequests = true
        history.send(Self.opened)
        #expect(await history.waitForHeldRequests(1))
        #expect(stream.requests.isEmpty)
        #expect(stream.cancelCount == 0)
        source.stop()
    }
}
