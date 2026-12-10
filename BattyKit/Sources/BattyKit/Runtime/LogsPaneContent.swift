// LogsPaneContent.swift

import Darwin
import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "LogsPaneContent")

/// A Logs Pane: this Mac's unified log, or a paired server's through `RemoteLogsSource`, filtered
/// by a `log` predicate.
///
/// Observed state changes only from source events and from the view's button and submit actions
/// (`docs/swiftui-observation-rules.md`). A batch is appended to a ring of the newest
/// `LogsRing.capacity` rows and published by assigning `rows` once, never per record, so the view
/// diffs at most once a flush tick.
@MainActor
@Observable
public final class LogsPaneContent: PaneContentLifecycle, RemoteViewStatusReporting {
    public struct Preset: Identifiable, Equatable, Sendable {
        public let title: String
        public let predicate: String
        public var id: String { title }
    }

    public private(set) var rows: [LogsRow] = []
    /// Bumped each time `rows` is assigned, so the view can follow the newest row from an
    /// event-origin change instead of a geometry callback.
    public private(set) var rowsVersion = 0
    public private(set) var status: LogsPaneStatus
    public private(set) var settings: LogsStreamSettings
    /// Records dropped because the Pane couldn't keep up, since it opened or was last cleared.
    public private(set) var droppedTotal: UInt64 = 0
    public private(set) var isFollowing = true

    /// The server this Pane reads; nil for this Mac.
    public let server: RemoteServerRef?
    /// Nil for this Mac. Written only from the source's status callback (gateway events and the
    /// source's own start, restart and resume), never from view code.
    public private(set) var remoteStatus: RemoteViewStatus?
    /// The last Load Earlier Records: running, what it loaded, or why not. Nil until one is asked
    /// for, and again after a hide, a predicate change or Clear.
    public private(set) var historyStatus: LogsHistoryStatus?
    /// The row a finished history load scrolls to, published with `historyScrollVersion` so the
    /// view scrolls from an event-origin change.
    public private(set) var historyScrollTarget: UInt64?
    public private(set) var historyScrollVersion = 0

    public var isLoadingHistory: Bool { historyStatus == .loading }

    @ObservationIgnored private var ring = LogsRing()
    @ObservationIgnored private let source: any LogsSource
    @ObservationIgnored private let controller = PaneLifecycleController()
    /// Whether the source has been told to stream (unpaused).
    @ObservationIgnored private var isSourceRunning = false
    /// Set when the Pane is hidden while it has rows, so the next `.started` adds a gap marker.
    @ObservationIgnored private var gapPending = false
    /// Set when a remote source reconnects, so the next `.started` adds a disconnected marker.
    @ObservationIgnored private var disconnectPending = false
    /// The `since` of the last top load that reached all the way back, so the next one continues
    /// further back instead of repeating it.
    @ObservationIgnored private var topReach: Date?
    @ObservationIgnored private var pendingHistory: HistoryLoad?
    @ObservationIgnored private let now: () -> Date

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public init(settings: LogsStreamSettings = LogsStreamSettings(predicate: ""), source: any LogsSource = LocalLogsSource(),
                server: RemoteServerRef? = nil, now: @escaping () -> Date = Date.init) {
        self.settings = settings
        self.source = source
        self.server = server
        self.now = now
        self.status = Self.waitingStatus(for: settings) ?? .paused
        if let remote = source as? RemoteLogsSource {
            remote.onStatus = { [weak self] status in self?.receive(status: status) }
        }
    }

    /// A Logs Pane reading `server`'s log.
    public convenience init(settings: LogsStreamSettings, server: RemoteServerRef,
                            data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                            capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] },
                            now: @escaping () -> Date = Date.init) {
        self.init(settings: settings,
                  source: RemoteLogsSource(server: server, data: data, capabilities: capabilities, now: now),
                  server: server, now: now)
    }

    /// A Logs Pane reading `source` with `settings` carried over from the Pane it replaces (Read
    /// from). Rows don't carry: they came from the other machine.
    static func switched(settings: LogsStreamSettings?, to source: PaneSource,
                         data: any RemoteDataSubscribing = GatewayRemoteData.shared) -> LogsPaneContent {
        let settings = settings ?? LogsStreamSettings(predicate: "")
        guard let server = source.server else { return LogsPaneContent(settings: settings) }
        return LogsPaneContent(settings: settings, server: server, data: data)
    }

    /// The presets the header offers: Batty's own subsystem and process for this Mac, Belfry's
    /// subsystems for a server (Belfry filters its own records unless the predicate names them).
    public var presets: [Preset] {
        server == nil ? Self.localPresets : Self.serverPresets
    }

    static var serverPresets: [Preset] {
        [
            Preset(
                title: String(localized: "Belfry", comment: "Logs Pane preset on a server: Belfry's log subsystem"),
                predicate: "subsystem == \"co.sstools.Belfry\""
            ),
            Preset(
                title: String(localized: "Belfry Beta", comment: "Logs Pane preset on a server: Belfry Beta's log subsystem"),
                predicate: "subsystem == \"co.sstools.Belfry.beta\""
            ),
        ]
    }

    /// "This app's subsystem" and "This process", both naming Batty itself.
    static var localPresets: [Preset] {
        [
            Preset(
                title: String(localized: "This App's Subsystem", comment: "Logs Pane preset: Batty's own log subsystem"),
                predicate: "subsystem == \"\(Logging.subsystem)\""
            ),
            Preset(
                title: String(localized: "This Process", comment: "Logs Pane preset: Batty's own process"),
                predicate: "processIdentifier == \(getpid())"
            ),
        ]
    }

    // MARK: - Lifecycle

    public func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, let to) = result else {
            logger.error("setUp: unexpected transition result \(String(describing: result), privacy: .public)")
            return
        }
        let run = to == .active && isRunnable
        // Before the source starts: a launch failure is delivered synchronously as `.refused`.
        if run { status = .starting }
        isSourceRunning = run
        source.start(settings: settings, paused: !run) { [weak self] event in
            self?.receive(event)
        }
    }

    public func setVisible(_ visible: Bool) {
        let result = controller.apply(visible ? .show : .hide)
        switch result {
        case .applied(_, .active):
            guard isRunnable else { return }
            status = .starting
            setSourceRunning(true)
        case .applied(_, .suspended):
            if !rows.isEmpty { gapPending = true }
            setSourceRunning(false)
            endHistory()
            if Self.waitingStatus(for: settings) == nil { status = .paused }
        default:
            break
        }
    }

    public func tearDown() {
        let result = controller.apply(.tearDown)
        if case .applied = result {
            source.stop()
            isSourceRunning = false
            pendingHistory = nil
        }
    }

    // MARK: - Actions (event origin only: button and submit handlers)

    /// Streams with `newSettings`: a blank predicate waits for one, one that fails Batty's checks
    /// shows why, and anything else replaces the running `log`.
    public func apply(_ newSettings: LogsStreamSettings) {
        endHistory()
        topReach = nil
        guard controller.phase != .tornDown, controller.phase != .notSetUp else {
            settings = newSettings
            status = Self.waitingStatus(for: newSettings) ?? .paused
            return
        }
        if newSettings != settings {
            settings = newSettings
        }
        if let waiting = Self.waitingStatus(for: newSettings) {
            setSourceRunning(false)
            source.restart(settings: newSettings)
            status = waiting
            return
        }
        guard controller.phase == .active else {
            source.restart(settings: newSettings)
            status = .paused
            return
        }
        status = .starting
        source.restart(settings: newSettings)
        setSourceRunning(true)
    }

    /// Runs `log` again with the current settings, after it ended or refused them.
    public func restart() {
        apply(settings)
    }

    public func clear() {
        source.cancelHistory()
        endHistory()
        topReach = nil
        ring.removeAll()
        rows = []
        rowsVersion += 1
        droppedTotal = 0
        gapPending = false
        disconnectPending = false
    }

    public func setFollowing(_ following: Bool) {
        guard following != isFollowing else { return }
        isFollowing = following
    }

    /// Why Load Earlier Records is disabled for this Pane (a server whose Belfry can't bound a
    /// history request), or nil.
    public var historyUnavailableReason: String? { source.historyUnavailableReason }

    /// Loads the records before the oldest row (`.top`) or in a marker row's gap, from a context
    /// menu. Never automatic. Turns Follow off so the next batch doesn't scroll away from them.
    ///
    /// One load may make up to `LogsHistory.maxPagesPerLoad` requests: when an answer left older
    /// records of its window out, the next asks for `[since, oldest record)`, and a window refused
    /// as too large or too slow is halved and asked again, down to `LogsHistory.minimumWindow`.
    public func loadHistory(_ anchor: LogsHistoryAnchor) {
        guard controller.phase == .active, isRunnable, !isLoadingHistory, historyUnavailableReason == nil else { return }
        if anchor == .top, ring.isFull {
            historyStatus = .paneFull
            return
        }
        guard let window = ring.historyWindow(for: anchor, now: now(), topReach: topReach) else { return }
        setFollowing(false)
        historyStatus = .loading
        let load = HistoryLoad(anchor: anchor, start: window.since, since: window.since, until: window.until)
        pendingHistory = load
        requestHistory(load)
    }

    private func requestHistory(_ load: HistoryLoad) {
        source.showHistory(LogsHistoryRequest(settings: settings, since: load.since, until: load.until)) { [weak self] result in
            self?.receive(history: result)
        }
    }

    // MARK: - Source events

    private func receive(history result: LogsHistoryResult) {
        guard controller.phase == .active, var load = pendingHistory else { return }
        let entries: [LogsEntry]
        let olderLeftOut: UInt64
        switch result {
        case .refused(let refusal):
            if refusal == .tooLarge || refusal == .timedOut, let since = load.halvedSince {
                load.since = since
                pendingHistory = load
                requestHistory(load)
                return
            }
            pendingHistory = nil
            historyStatus = .refused(refusal)
            return
        case .records(let records, let leftOut):
            entries = records
            olderLeftOut = leftOut
        }
        let merge = ring.insertHistory(entries, anchor: load.anchor, since: load.since, until: load.until,
                                       olderLeftOut: olderLeftOut, reachedStart: load.since == load.start)
        if merge.anchorGone {
            pendingHistory = nil
            historyStatus = nil
            return
        }
        load.pages += 1
        load.inserted += merge.inserted
        if merge.inserted > 0 || merge.markerFilled {
            publishRows()
        }
        let target: UInt64? = if let first = merge.firstInsertedID {
            first
        } else if case .marker(let id) = load.anchor, !merge.markerFilled {
            id
        } else {
            nil
        }
        if let target {
            historyScrollTarget = target
            historyScrollVersion += 1
        }
        if olderLeftOut > 0, let oldest = entries.first?.time, oldest > load.since,
           load.pages < LogsHistory.maxPagesPerLoad, !(load.anchor == .top && ring.isFull) {
            load.until = oldest
            pendingHistory = load
            requestHistory(load)
            return
        }
        pendingHistory = nil
        switch load.anchor {
        case .top:
            if merge.leftOut == 0 { topReach = load.since }
            if load.inserted == 0, merge.leftOut == 0 {
                historyStatus = .nothingEarlier
            } else {
                historyStatus = .loaded(count: load.inserted, olderLeftOut: merge.leftOut, markerFilled: nil)
            }
        case .marker:
            historyStatus = .loaded(count: load.inserted, olderLeftOut: merge.leftOut, markerFilled: merge.markerFilled)
        }
    }

    /// Forgets a load the source has already cancelled (hide, restart) or is about to.
    private func endHistory() {
        pendingHistory = nil
        if historyStatus != nil { historyStatus = nil }
    }

    private func receive(_ event: LogsSourceEvent) {
        guard controller.phase == .active else { return }
        switch event {
        case .started:
            status = .streaming
            let gap = appendPendingGap()
            let disconnected = appendPendingDisconnect()
            if gap || disconnected { publishRows() }
        case .reconnected:
            if !ring.rows.isEmpty { disconnectPending = true }
        case .batch(let entries, let dropped):
            // A flush tick can deliver the first batch before the `.started` hop runs.
            _ = appendPendingGap()
            _ = appendPendingDisconnect()
            ring.append(entries, dropped: dropped)
            if dropped > 0 {
                let (total, overflow) = droppedTotal.addingReportingOverflow(dropped)
                droppedTotal = overflow ? .max : total
            }
            publishRows()
        case .refused(let message):
            status = LogsQueryValidation.error(for: settings) != nil ? .invalid(message) : .refused(message)
        case .ended(let message):
            status = .ended(message)
        }
    }

    /// Adds the "Paused while hidden" row once, ahead of the first rows after a resume.
    private func appendPendingGap() -> Bool {
        defer { gapPending = false }
        guard gapPending, !ring.rows.isEmpty else { return false }
        ring.appendGap()
        return true
    }

    /// Adds the "Disconnected" row once, ahead of the first rows after a reconnect.
    private func appendPendingDisconnect() -> Bool {
        defer { disconnectPending = false }
        guard disconnectPending, !ring.rows.isEmpty else { return false }
        ring.appendDisconnected()
        return true
    }

    private func receive(status: RemoteViewStatus) {
        guard controller.phase != .tornDown, status != remoteStatus else { return }
        remoteStatus = status
    }

    private func publishRows() {
        rows = ring.rows
        rowsVersion += 1
    }

    // MARK: - Helpers

    private var isRunnable: Bool {
        Self.waitingStatus(for: settings) == nil
    }

    private func setSourceRunning(_ running: Bool) {
        guard running != isSourceRunning else { return }
        isSourceRunning = running
        source.setPaused(!running)
    }

    /// `.idle` for a blank predicate, `.invalid` for one Batty refuses; nil when it can stream.
    static func waitingStatus(for settings: LogsStreamSettings) -> LogsPaneStatus? {
        if settings.isPredicateBlank { return .idle }
        if let message = LogsQueryValidation.error(for: settings) { return .invalid(message) }
        return nil
    }
}

/// One Load Earlier Records in progress: where it goes, the span it started with, and the window
/// of the request in flight.
private struct HistoryLoad {
    let anchor: LogsHistoryAnchor
    /// The original window's start; a marker is filled only by an answer that reached it.
    let start: Date
    var since: Date
    var until: Date
    var pages = 0
    var inserted = 0

    /// The start of the window's later half, or nil past `LogsHistory.minimumWindow`.
    var halvedSince: Date? {
        let half = until.timeIntervalSince(since) / 2
        guard half >= LogsHistory.minimumWindowInterval else { return nil }
        return until.addingTimeInterval(-half)
    }
}
