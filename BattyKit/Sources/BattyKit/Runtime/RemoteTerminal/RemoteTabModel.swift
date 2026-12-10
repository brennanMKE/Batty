// RemoteTabModel.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation

/// A remote Tab's connection as the UI reads it. Written only from the
/// bridge's state changes (event-origin), hopped to the main actor.
@MainActor
@Observable
public final class RemoteTabModel {
    /// Connecting and reconnecting show in the Pane only after this long,
    /// so a quick reconnect doesn't flash.
    static let stripDelay: Duration = .seconds(2)

    public private(set) var server: RemoteServerRef
    /// The create request's folder on the server; nil for an attach.
    public let requestedWorkingDirectory: String?
    public private(set) var terminalID: String?
    public private(set) var connection: RemoteConnectionState = .connecting
    /// The controller's grid, from `geometry`.
    public private(set) var lastGrid: TerminalGrid?
    public private(set) var metadata: TerminalMetadata?
    /// Kept for the remote terminals list; never shown in the Session row.
    public private(set) var status: TerminalStatusReport?
    /// How a Project slot found its terminal; nil for other Tabs and until
    /// the bridge resolves it.
    public private(set) var slotResolution: SlotResolution?
    /// The Project slot terminal another device or the server started, while
    /// this Tab observes it; nil otherwise. Offers Start My Own.
    public private(set) var observedSlot: ObservedSlot?
    /// Why the last Start My Own went back to observing.
    public private(set) var startOwnError: GatewayCallError?
    /// The Pane's one-line strip; nil while live.
    public private(set) var stripText: String?

    @ObservationIgnored private let clock: any SchedulingClock
    /// The pending delayed strip write; tests await it.
    @ObservationIgnored private(set) var stripTask: Task<Void, Never>?
    /// Called once the server refuses to let this Mac create the terminal.
    @ObservationIgnored var onCreateRefused: (@MainActor (RemoteServerRef) -> Void)?
    /// One-shot waiters for the first reported folder. Ignored by
    /// observation: registering one must not invalidate views.
    @ObservationIgnored private var workingDirectoryWaiters: [UUID: @MainActor (String?) -> Void] = [:]
    /// One-shot callbacks waiting for `terminalID`, keyed by their token.
    @ObservationIgnored private var terminalIDWaiters: [UUID: @MainActor (String?) -> Void] = [:]
    @ObservationIgnored private var slotResolutionWaiters: [@MainActor (SlotResolution?) -> Void] = []

    /// `terminalID` is the terminal an attach or restore already names, so a
    /// Process Status following this Tab finds it before the Tab first shows.
    init(server: RemoteServerRef, requestedWorkingDirectory: String? = nil, terminalID: String? = nil, clock: any SchedulingClock = SystemClock()) {
        self.server = server
        self.requestedWorkingDirectory = requestedWorkingDirectory
        self.terminalID = terminalID
        self.clock = clock
    }

    /// A restored Tab knows only its server's pin until the paired servers
    /// load; this gives it the short name. Event-origin only.
    func updateServerName(_ name: String) {
        guard server.name != name else { return }
        server.name = name
        if stripText != nil {
            stripText = RemoteTabStatusText.strip(connection, server: name)
        }
    }

    /// Calls `body` once with the server-reported folder, or with nil if
    /// the terminal stops or ends before reporting one.
    func whenWorkingDirectoryKnown(_ body: @escaping @MainActor (String?) -> Void) -> UUID {
        let token = UUID()
        workingDirectoryWaiters[token] = body
        return token
    }

    func cancelWorkingDirectoryWait(_ token: UUID) {
        workingDirectoryWaiters[token] = nil
    }

    var hasWorkingDirectoryWaitersForTesting: Bool { !workingDirectoryWaiters.isEmpty }
    var hasTerminalIDWaitersForTesting: Bool { !terminalIDWaiters.isEmpty }

    private func notifyWorkingDirectoryWaiters() {
        guard !workingDirectoryWaiters.isEmpty else { return }
        let answer: String?
        if let folder = metadata?.workingDirectory, !folder.isEmpty {
            answer = folder
        } else if hasStoppedOrEnded {
            answer = nil
        } else {
            return
        }
        let waiters = workingDirectoryWaiters.values
        workingDirectoryWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    public var isConnectedOrConnecting: Bool { connection.isConnectedOrConnecting }

    public var statusLine: String {
        RemoteTabStatusText.statusLine(connection, server: server.name, observedSlot: observedSlot, startOwnError: startOwnError)
    }

    /// True while a live stream can end the terminal.
    public var canEndRemoteTerminal: Bool {
        guard terminalID != nil else { return false }
        if case .live = connection { return true }
        return false
    }

    /// Try Again applies.
    public var canRetry: Bool {
        switch connection {
        case .reconnecting, .stopped(.unavailable), .stopped(.notPaired), .stopped(.refused): true
        default: false
        }
    }

    /// The chip's glyph and whether it is dimmed.
    public var chipIndicator: BattyTabChip.RemoteIndicator {
        let (symbol, dimmed): (String, Bool) = switch connection {
        case .live(.controller): ("network", false)
        case .live(.observer): ("eye", false)
        case .connecting, .reconnecting: ("arrow.triangle.2.circlepath", true)
        case .stopped: ("network.slash", false)
        case .ended: ("stop.circle", true)
        }
        return BattyTabChip.RemoteIndicator(systemImage: symbol, dimmed: dimmed, server: server.name)
    }

    /// Calls `body` once, from a later `apply`, with the terminal id as soon
    /// as it is known, or with nil if the terminal stops or ends first. A
    /// caller that already sees an id or a stopped connection doesn't wait.
    func whenTerminalIDKnown(_ body: @escaping @MainActor (String?) -> Void) -> UUID {
        let token = UUID()
        terminalIDWaiters[token] = body
        return token
    }

    func cancelTerminalIDWait(_ token: UUID) {
        terminalIDWaiters[token] = nil
    }

    var hasStoppedOrEnded: Bool {
        switch connection {
        case .stopped, .ended: true
        default: false
        }
    }

    private func notifyTerminalIDWaiters() {
        guard !terminalIDWaiters.isEmpty else { return }
        let answer: String?
        if let terminalID {
            answer = terminalID
        } else if hasStoppedOrEnded {
            answer = nil
        } else {
            return
        }
        let waiters = terminalIDWaiters.values
        terminalIDWaiters.removeAll()
        for waiter in waiters { waiter(answer) }
    }

    /// Calls `body` once with how a Project slot found its terminal, or with
    /// nil if the Tab stops or ends first. Immediately when already known.
    func whenSlotResolved(_ body: @escaping @MainActor (SlotResolution?) -> Void) {
        if let slotResolution {
            body(slotResolution)
        } else if hasStoppedOrEnded {
            body(nil)
        } else {
            slotResolutionWaiters.append(body)
        }
    }

    private func notifySlotResolutionWaiters() {
        guard !slotResolutionWaiters.isEmpty, slotResolution != nil || hasStoppedOrEnded else { return }
        let waiters = slotResolutionWaiters
        slotResolutionWaiters.removeAll()
        for waiter in waiters { waiter(slotResolution) }
    }

    func apply(_ snapshot: RemoteTerminalSnapshot) {
        defer { notifyWorkingDirectoryWaiters() }
        defer { notifySlotResolutionWaiters() }
        defer { notifyTerminalIDWaiters() }
        if terminalID != snapshot.terminalID { terminalID = snapshot.terminalID }
        if lastGrid != snapshot.grid { lastGrid = snapshot.grid }
        if metadata != snapshot.metadata { metadata = snapshot.metadata }
        if status != snapshot.status { status = snapshot.status }
        if slotResolution != snapshot.slotResolution { slotResolution = snapshot.slotResolution }
        if observedSlot != snapshot.observedSlot { observedSlot = snapshot.observedSlot }
        if startOwnError != snapshot.startOwnError {
            startOwnError = snapshot.startOwnError
            if let error = startOwnError,
               RemoteTerminalError(error, operation: .create, serverName: server.name).kind == .cantCreate {
                onCreateRefused?(server)
            }
        }
        guard connection != snapshot.connection else { return }
        connection = snapshot.connection
        updateStrip()
        if case .stopped(.createFailed(let error)) = connection,
           RemoteTerminalError(error, operation: .create, serverName: server.name).kind == .cantCreate {
            onCreateRefused?(server)
        }
    }

    private func updateStrip() {
        stripTask?.cancel()
        stripTask = nil
        let state = connection
        switch state {
        case .live:
            stripText = nil
        case .stopped, .ended:
            stripText = RemoteTabStatusText.strip(state, server: server.name)
        case .connecting, .reconnecting:
            // Already showing: a later attempt keeps the strip up.
            if stripText != nil {
                stripText = RemoteTabStatusText.strip(state, server: server.name)
                return
            }
            let clock = clock
            stripTask = Task { [weak self] in
                await clock.sleep(for: Self.stripDelay)
                guard !Task.isCancelled, let self, connection == state else { return }
                stripText = RemoteTabStatusText.strip(state, server: server.name)
            }
        }
    }
}
