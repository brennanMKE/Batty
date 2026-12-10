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

    @ObservationIgnored private var ring = LogsRing()
    @ObservationIgnored private let source: any LogsSource
    @ObservationIgnored private let controller = PaneLifecycleController()
    /// Whether the source has been told to stream (unpaused).
    @ObservationIgnored private var isSourceRunning = false
    /// Set when the Pane is hidden while it has rows, so the next `.started` adds a gap marker.
    @ObservationIgnored private var gapPending = false
    /// Set when a remote source reconnects, so the next `.started` adds a disconnected marker.
    @ObservationIgnored private var disconnectPending = false

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public init(settings: LogsStreamSettings = LogsStreamSettings(predicate: ""), source: any LogsSource = LocalLogsSource(),
                server: RemoteServerRef? = nil) {
        self.settings = settings
        self.source = source
        self.server = server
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
                  server: server)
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
        }
    }

    // MARK: - Actions (event origin only: button and submit handlers)

    /// Streams with `newSettings`: a blank predicate waits for one, one that fails Batty's checks
    /// shows why, and anything else replaces the running `log`.
    public func apply(_ newSettings: LogsStreamSettings) {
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

    // MARK: - Source events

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
