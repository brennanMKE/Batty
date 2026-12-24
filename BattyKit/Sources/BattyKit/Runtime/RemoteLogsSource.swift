// RemoteLogsSource.swift

import BelfryProtocol
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteLogsSource")

/// Streams a paired server's log through Belfry's `logs/1 stream` subscription. The server paces
/// batches, so there is no clock here. It never falls back to this Mac: with the remote views gate
/// closed it reports `.gateOff` and holds nothing.
///
/// A query the server can't serve (no `logs/1` in its capabilities, or another dialect) is never
/// sent: the source reports `.stopped` instead. Refusals the Pane can act on (`log`'s own
/// message, a limit, a timeout) are delivered as `.refused`, and the connection state goes to
/// `onStatus`.
///
/// **History** opens its own `logs/1 history` subscription per request, never the stream's (which
/// may be paused, refused, or shared with other Panes), sends one `show` for `[since, until)` after
/// `opened`, and cancels the subscription when the answer comes or the request is cancelled. Only
/// a server listing `ServerCapability.logsShowUntil` is asked: an older one ignores `until` and
/// would answer its newest records again.
///
/// No log line per batch or record: a Pane streaming Batty's own subsystem must not feed itself.
@MainActor
public final class RemoteLogsSource: LogsSource {
    public enum Offer: Equatable, Sendable {
        /// The server's capabilities aren't known yet; the open is sent and a refusal mapped.
        case unknown
        case macOS
        case otherDialect(String)
        case notOffered
    }

    public let server: RemoteServerRef
    /// Set by the content before `start`. Main-actor calls, from `start`, `restart`, `setPaused`
    /// and gateway events.
    public var onStatus: (@MainActor (RemoteViewStatus) -> Void)?

    private let data: any RemoteDataSubscribing
    private let capabilities: @MainActor (String) -> [String]?
    private let now: () -> Date

    private var settings = LogsStreamSettings(predicate: "")
    private var onEvent: (@MainActor (LogsSourceEvent) -> Void)?
    private var isPaused = true
    private var isStopped = false
    private var subscription: (any RemoteDataSubscription)?
    /// Whether the current subscription has seen `opened`.
    private var isOpened = false
    /// The last delivered `seq` since the latest `opened`.
    private var lastSeq: UInt64?
    private var lastUpdated: Date?
    /// Set by `interrupted`, so the next `opened` delivers `.reconnected` first.
    private var reconnectPending = false
    private var loggedDecodeFailure = false

    private var historySubscription: (any RemoteDataSubscription)?
    private var historyRequest: LogsHistoryRequest?
    private var historyOnResult: (@MainActor (LogsHistoryResult) -> Void)?
    private var historyTask: Task<Void, Never>?
    private var historyGeneration = 0

    /// `capabilities` gives a server's own capability list by pin, nil while unknown.
    public init(server: RemoteServerRef,
                data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] },
                now: @escaping () -> Date = Date.init) {
        self.server = server
        self.data = data
        self.capabilities = capabilities
        self.now = now
    }

    /// The open every Pane builds for `settings`, byte for byte, so the gateway shares one Belfry
    /// subscription between identical Panes. The default level is left out.
    public static func open(_ settings: LogsStreamSettings) -> DataOpen {
        let params = LogStreamParams(query: .predicate(settings.predicate),
                                     level: settings.level == .default ? nil : settings.level.belfryLevel)
        return DataOpen(service: DataServiceName.logs, version: LogsService.version, topic: LogsService.Topic.stream,
                        params: try? JSONValue(encoding: params))
    }

    /// What `capabilities` (a server's `ServerInfo.capabilities`) says about `logs/1`.
    public static func offer(_ capabilities: [String]?) -> Offer {
        guard let capabilities else { return .unknown }
        let logs = capabilities.dataCapabilities.filter { $0.name == DataServiceName.logs && $0.major == LogsService.version }
        guard !logs.isEmpty else { return .notOffered }
        if logs.contains(where: { $0.dialect == LogDialect.macOS }) { return .macOS }
        if let dialect = logs.compactMap(\.dialect).first { return .otherDialect(dialect) }
        return .unknown
    }

    // MARK: LogsSource

    public func start(settings: LogsStreamSettings, paused: Bool, onEvent: @escaping @MainActor (LogsSourceEvent) -> Void) {
        guard !isStopped, self.onEvent == nil else { return }
        self.settings = settings
        self.onEvent = onEvent
        isPaused = paused
        begin()
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused { cancelHistory() }
        guard let subscription else {
            if !paused { begin() }
            return
        }
        subscription.setPaused(paused)
        if !paused, isOpened {
            onEvent?(.started)
        }
    }

    /// Paused, the settings are stored and the old subscription is cancelled; the next resume
    /// subscribes with them.
    public func restart(settings: LogsStreamSettings) {
        guard !isStopped else { return }
        self.settings = settings
        cancelHistory()
        endSubscription()
        guard !isPaused else { return }
        begin()
    }

    public func stop() {
        guard !isStopped else { return }
        cancelHistory()
        isStopped = true
        endSubscription()
        onEvent = nil
        onStatus = nil
    }

    // MARK: Subscribing

    private func begin() {
        if let message = LogsQueryValidation.error(for: settings) {
            // Paused, the content is waiting for a predicate and shows its own status.
            if !isPaused { onEvent?(.refused(message: message)) }
            return
        }
        switch Self.offer(capabilities(server.pin)) {
        case .notOffered:
            logger.info("logs/1 isn't offered by \(self.server.logLabel, privacy: .public); not subscribing")
            onStatus?(.stopped(RemoteLogsText.notOfferedError(server: server.name)))
            return
        case .otherDialect(let dialect):
            logger.info("logs/1 on \(self.server.logLabel, privacy: .public) speaks \(dialect, privacy: .public); not subscribing")
            onStatus?(.stopped(RemoteLogsText.otherDialectError(server: server.name, dialect: dialect)))
            return
        case .macOS, .unknown:
            break
        }
        let subscription = data.subscribe(server: server, open: Self.open(settings), paused: isPaused) { [weak self] event in
            self?.handle(event)
        }
        guard let subscription else {
            logger.info("gate off for \(self.server.logLabel, privacy: .public)")
            onStatus?(.gateOff)
            return
        }
        logger.info("logs/1 stream on \(self.server.logLabel, privacy: .public), level \(self.settings.level.rawValue, privacy: .public), predicate \(self.settings.predicate, privacy: .private)")
        self.subscription = subscription
        onStatus?(.connecting)
    }

    private func endSubscription() {
        subscription?.cancel()
        subscription = nil
        isOpened = false
        lastSeq = nil
        reconnectPending = false
    }

    // MARK: Events

    func handle(_ event: RemoteDataEvent) {
        guard !isStopped else { return }
        switch event {
        case .opened:
            logger.info("logs/1 stream opened on \(self.server.logLabel, privacy: .public)")
            isOpened = true
            lastSeq = nil
            onStatus?(.live)
            let reconnected = reconnectPending
            reconnectPending = false
            guard !isPaused else { return }
            if reconnected { onEvent?(.reconnected) }
            onEvent?(.started)
        case .events(let seq, let json, let droppedHere):
            if let lastSeq, seq <= lastSeq { return }
            lastSeq = seq
            let batch: LogBatch
            do {
                batch = try BelfryJSON.decoder().decode(LogBatch.self, from: json)
            } catch {
                if !loggedDecodeFailure {
                    loggedDecodeFailure = true
                    logger.error("logs/1 batch from \(self.server.logLabel, privacy: .public) didn't decode (\(json.count, privacy: .public) bytes)")
                }
                return
            }
            lastUpdated = now()
            let (sum, overflow) = batch.dropped.addingReportingOverflow(droppedHere)
            let dropped = overflow ? UInt64.max : sum
            guard !batch.records.isEmpty || dropped > 0, !isPaused else { return }
            onEvent?(.batch(entries: batch.records.map(LogsEntry.init), dropped: dropped))
        case .snapshot:
            break
        case .interrupted(let error, _, _):
            reconnectPending = true
            onStatus?(.interrupted(error, lastUpdated: lastUpdated))
        case .notPermitted(let error):
            // The subscription stays: `opened` follows if the server grants logs.
            logger.info("logs/1 stream on \(self.server.logLabel, privacy: .public) not permitted; waiting")
            isOpened = false
            lastSeq = nil
            reconnectPending = false
            onStatus?(.stopped(RemoteLogsText.notPermittedError(error, server: server.name)))
        case .needsUser(let error):
            reconnectPending = reconnectPending || isOpened
            isOpened = false
            lastSeq = nil
            onStatus?(.stopped(error))
        case .ended(let error):
            let wasOpened = isOpened
            subscription = nil
            isOpened = false
            lastSeq = nil
            reconnectPending = false
            logger.info("logs/1 stream on \(self.server.logLabel, privacy: .public) \(wasOpened ? "ended" : "refused", privacy: .public): \(error.kind.rawValue, privacy: .public)")
            ended(error, wasOpened: wasOpened)
        }
    }

    private func ended(_ error: RemoteTerminalError, wasOpened: Bool) {
        let name = server.name
        func refuse(_ message: String) {
            onStatus?(.live)
            onEvent?(.refused(message: message))
        }
        // Only the server's own code picks Logs-specific text: a `.notPermitted` policy close
        // (not paired) has no device setting to turn on.
        let isLogsPermission = error.serverCode == DataErrorCode.notPermitted.rawValue
            || error.serverCode == DataEndReason.permissionRemoved.rawValue
        switch error.kind {
        case .notPermitted where isLogsPermission:
            onStatus?(.stopped(RemoteLogsText.notPermittedError(error, server: name)))
        case .unsupportedService:
            if error.serverCode == DataErrorCode.unsupportedDialect.rawValue {
                let dialect: String? = if case .otherDialect(let d) = Self.offer(capabilities(server.pin)) { d } else { nil }
                onStatus?(.stopped(RemoteLogsText.otherDialectError(server: name, dialect: dialect)))
            } else {
                onStatus?(.stopped(RemoteLogsText.notOfferedError(server: name)))
            }
        case .invalidRequest:
            let message = error.serverMessage.flatMap { $0.isEmpty ? nil : $0 } ?? error.message
            if wasOpened {
                onStatus?(.live)
                onEvent?(.ended(message: message))
            } else {
                refuse(message)
            }
        case .rateLimited:
            refuse(RemoteLogsText.limit(reason: error.serverReason, serverMessage: error.serverMessage, server: name))
        case .timedOut where !wasOpened:
            refuse(RemoteLogsText.timedOut(server: name))
        case .serverError:
            let text = RemoteLogsText.onServer(error.serverMessage.flatMap { $0.isEmpty ? nil : $0 } ?? error.message, server: name)
            onStatus?(.live)
            if wasOpened {
                onEvent?(.ended(message: text))
            } else {
                onEvent?(.refused(message: text))
            }
        default:
            onStatus?(.stopped(error))
        }
    }

    // MARK: History

    /// The open every history load sends: no params, so the gateway may share it between Panes.
    public static func historyOpen() -> DataOpen {
        DataOpen(service: DataServiceName.logs, version: LogsService.version, topic: LogsService.Topic.history)
    }

    /// `show`'s params for `request`.
    static func showParams(_ request: LogsHistoryRequest) -> LogShowParams {
        LogShowParams(query: .predicate(request.settings.predicate), since: LogTime(request.since),
                      until: LogTime(request.until), limit: request.limit,
                      level: request.settings.level == .default ? nil : request.settings.level.belfryLevel)
    }

    /// Nil when the server's info lists `logs/1` for macOS and `logs.showUntil`; otherwise why
    /// Load Earlier Records isn't offered. Unknown capabilities count as not offered.
    public var historyUnavailableReason: String? {
        let capabilities = capabilities(server.pin)
        switch Self.offer(capabilities) {
        case .notOffered:
            return RemoteLogsText.notOffered(server: server.name)
        case .otherDialect(let dialect):
            return RemoteLogsText.otherDialect(server: server.name, dialect: dialect)
        case .macOS, .unknown:
            break
        }
        guard capabilities?.contains(ServerCapability.logsShowUntil) == true else {
            return LogsHistoryText.needsNewerBelfry(server: server.name)
        }
        return nil
    }

    public func showHistory(_ request: LogsHistoryRequest, onResult: @escaping @MainActor (LogsHistoryResult) -> Void) {
        guard !isStopped, !isPaused else { return }
        cancelHistory()
        if let message = LogsQueryValidation.error(for: request.settings) {
            onResult(.refused(.badQuery(message)))
            return
        }
        if let reason = historyUnavailableReason {
            onResult(.refused(.unavailable(reason)))
            return
        }
        historyGeneration += 1
        let captured = historyGeneration
        let subscription = data.subscribe(server: server, open: Self.historyOpen(), paused: false) { [weak self] event in
            self?.handleHistory(event, generation: captured)
        }
        guard let subscription else {
            onResult(.refused(.unavailable(RemoteViewStatusText.gateOff(server: server.name))))
            return
        }
        logger.info("logs/1 history on \(self.server.logLabel, privacy: .public), level \(request.settings.level.rawValue, privacy: .public), predicate \(request.settings.predicate, privacy: .private)")
        historySubscription = subscription
        historyRequest = request
        historyOnResult = onResult
    }

    public func cancelHistory() {
        guard historySubscription != nil || historyOnResult != nil else { return }
        historyGeneration += 1
        endHistory()
    }

    private func endHistory() {
        historyTask?.cancel()
        historyTask = nil
        historySubscription?.cancel()
        historySubscription = nil
        historyRequest = nil
        historyOnResult = nil
    }

    private func finishHistory(_ result: LogsHistoryResult, generation captured: Int) {
        guard captured == historyGeneration else { return }
        let onResult = historyOnResult
        historyGeneration += 1
        endHistory()
        onResult?(result)
    }

    private func handleHistory(_ event: RemoteDataEvent, generation captured: Int) {
        guard captured == historyGeneration, !isStopped else { return }
        switch event {
        case .opened:
            guard historyTask == nil, let subscription = historySubscription, let request = historyRequest else { return }
            let params: JSONValue
            do {
                params = try JSONValue(encoding: Self.showParams(request))
            } catch {
                finishHistory(.refused(.failed(error.localizedDescription)), generation: captured)
                return
            }
            let name = server.name
            historyTask = Task { [weak self] in
                let answer: JSONValue
                do throws(RemoteTerminalError) {
                    answer = try await subscription.request(DataRequest(name: LogsService.Request.show, params: params))
                } catch {
                    guard let self, let refusal = Self.historyRefusal(error, server: name) else { return }
                    logger.info("logs/1 show on \(self.server.logLabel, privacy: .public) refused: \(error.kind.rawValue, privacy: .public)")
                    self.finishHistory(.refused(refusal), generation: captured)
                    return
                }
                guard let self else { return }
                let batch: LogBatch
                do {
                    batch = try answer.decode(LogBatch.self)
                } catch {
                    logger.error("logs/1 show answer from \(self.server.logLabel, privacy: .public) didn't decode")
                    self.finishHistory(.refused(.failed(RemoteLogsText.unreadableHistory(server: name))), generation: captured)
                    return
                }
                logger.info("logs/1 show on \(self.server.logLabel, privacy: .public) answered \(batch.records.count, privacy: .public) records, \(batch.dropped, privacy: .public) older left out")
                self.finishHistory(.records(batch.records.map(LogsEntry.init), olderLeftOut: batch.dropped), generation: captured)
            }
        case .snapshot, .events:
            break
        case .interrupted(let error, _, _):
            finishHistory(.refused(.unavailable(error.message)), generation: captured)
        case .notPermitted:
            finishHistory(.refused(.unavailable(RemoteLogsText.notPermitted(server: server.name))), generation: captured)
        case .needsUser(let error), .ended(let error):
            let refusal = Self.historyRefusal(error, server: server.name) ?? .unavailable(error.message)
            finishHistory(.refused(refusal), generation: captured)
        }
    }

    /// What a failed `show` (or a history open refused or ended) means to the Pane; nil for
    /// `.cancelled`, which is silent.
    static func historyRefusal(_ error: RemoteTerminalError,
                               server: String = RemoteTerminalError.genericServerName) -> LogsHistoryRefusal? {
        let serverMessage = error.serverMessage.flatMap { $0.isEmpty ? nil : $0 }
        switch error.kind {
        case .cancelled:
            return nil
        case .rateLimited:
            switch error.serverReason {
            case DataErrorReason.showBusy?: return .busy
            case DataErrorReason.showTooLarge?: return .tooLarge
            case .some: return .otherLimit
            case nil: break
            }
            guard let serverMessage else { return .otherLimit }
            if serverMessage.contains(LogsHistoryText.busyMarker) { return .busy }
            if serverMessage.contains(LogsHistoryText.tooLargeMarker) { return .tooLarge }
            return .otherLimit
        case .timedOut:
            return .timedOut
        case .invalidRequest:
            return .badQuery(serverMessage ?? error.message)
        case .serverError:
            return .failed(serverMessage ?? error.message)
        case .notPermitted where error.serverCode == DataErrorCode.notPermitted.rawValue
            || error.serverCode == DataEndReason.permissionRemoved.rawValue:
            return .unavailable(RemoteLogsText.notPermitted(server: server))
        default:
            return .unavailable(error.message)
        }
    }

    // Deliberately no `deinit` cleanup: release happens synchronously in `stop()`
    // (`docs/pane-view-lifecycle.md` §5, the #0289 lesson).
}

/// The Logs Pane's copy for a server's refusals.
public nonisolated enum RemoteLogsText {
    static let deviceLimitMarker = "per device"
    static let serverLimitMarker = "distinct"

    public static func notOffered(server: String) -> String {
        String(localized: "\(server) doesn't offer its log. Belfry serves logs only on a Mac, only when it runs as an administrator, and only in a recent version.",
               comment: "Remote Logs Pane: the server doesn't offer logs/1")
    }

    public static func otherDialect(server: String, dialect: String?) -> String {
        if let dialect {
            return String(localized: "\(server)'s Belfry doesn't serve this view: its log is \(dialect), which Batty can't read yet.",
                          comment: "Remote Logs Pane: the server's log speaks a query dialect Batty has no UI for; the dialect name")
        }
        return String(localized: "\(server)'s Belfry doesn't serve this view: its log is a kind Batty can't read yet.",
                      comment: "Remote Logs Pane: the server's log speaks a query dialect Batty has no UI for")
    }

    public static func notPermitted(server: String) -> String {
        String(localized: "\(server) doesn't let this Mac read its log. On \(server), turn on \u{201C}Read this Mac\u{2019}s logs\u{201D} for this Mac in Belfry\u{2019}s Devices window.",
               comment: "Remote Logs Pane: this Mac lacks the server's logs permission")
    }

    public static func deviceLimit(server: String) -> String {
        let most = LogsService.maxSubscriptionsPerDevice
        return String(localized: "This Mac is already streaming \(server)'s log to \(most) views. Close one of those Logs Panes, or give this one the same predicate and level so they share a stream.",
                      comment: "Remote Logs Pane: this Mac reached the server's per-device logs limit; the server and the limit")
    }

    public static func serverLimit(server: String) -> String {
        let most = LogsService.maxProcessesPerHost
        return String(localized: "\(server) is already streaming its log for \(most) different queries. Use one of those predicates, or try again when one closes.",
                      comment: "Remote Logs Pane: the server reached its limit of distinct log streams; the server and the limit")
    }

    public static func genericLimit(server: String) -> String {
        String(localized: "\(server) is at its log stream limit.",
               comment: "Remote Logs Pane: the server refused for a limit Batty can't tell apart")
    }

    /// Which limit a `limit` refusal hit: by Belfry's `reason`, else (an older server sends none)
    /// by its message text, else the generic text.
    public static func limit(reason: String?, serverMessage: String?, server: String) -> String {
        switch reason {
        case DataErrorReason.perDevice?: return deviceLimit(server: server)
        case DataErrorReason.perHost?: return serverLimit(server: server)
        case .some: return genericLimit(server: server)
        case nil: break
        }
        guard let serverMessage else { return genericLimit(server: server) }
        if serverMessage.contains(deviceLimitMarker) { return deviceLimit(server: server) }
        if serverMessage.contains(serverLimitMarker) { return serverLimit(server: server) }
        return genericLimit(server: server)
    }

    public static func timedOut(server: String) -> String {
        String(localized: "\(server)'s log didn't start within 10 seconds.",
               comment: "Remote Logs Pane: the server's log process didn't start in time")
    }

    public static func unreadableHistory(server: String) -> String {
        String(localized: "\(server)'s log history didn't arrive in a form Batty can read.",
               comment: "Remote Logs Pane: a history answer from the server didn't decode; the server")
    }

    public static func onServer(_ message: String, server: String) -> String {
        String(localized: "On \(server): \(message)",
               comment: "Remote Logs Pane: the server's own message about its log stream; the server and the message")
    }

    static func notOfferedError(server: String) -> RemoteTerminalError {
        RemoteTerminalError(kind: .unsupportedService, category: .serverProblem, message: notOffered(server: server))
    }

    static func otherDialectError(server: String, dialect: String?) -> RemoteTerminalError {
        RemoteTerminalError(kind: .unsupportedService, category: .serverProblem, message: otherDialect(server: server, dialect: dialect))
    }

    static func notPermittedError(_ error: RemoteTerminalError, server: String) -> RemoteTerminalError {
        RemoteTerminalError(kind: error.kind, category: error.category, message: notPermitted(server: server),
                            remedy: error.remedy, retry: error.retry, detail: error.detail, usage: error.usage,
                            serverMessage: error.serverMessage, serverReason: error.serverReason, serverCode: error.serverCode)
    }
}
