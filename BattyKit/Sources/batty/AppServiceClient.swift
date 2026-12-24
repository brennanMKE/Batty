// AppServiceClient.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppServiceClient")

/// Step 5 of the connect dance: a direct `NSXPCConnection` to the app's
/// endpoint (the broker is no longer involved), and the one-shot
/// request/reply call the whole track was built for.
///
/// One connect/call/wait dance (`perform(verb:requestPayload:...)`) is
/// shared by every verb (`status` #0271; `list`/`sessionInfo` #0274) —
/// only the verb string, optional request payload, and decoded reply type
/// differ. Extracted from #0271's original `status`-only implementation
/// when #0274 added two more verbs with an identical shape.
nonisolated enum AppServiceClient {
    enum Outcome<Payload: Sendable>: Sendable {
        case success(Payload)
        /// The connection to the app itself failed — the endpoint the broker
        /// handed back is stale (app died between registering and this
        /// connection, or mid-poll).
        case unreachable
        /// The request was sent and no answer came back, so it isn't known
        /// whether the app did it.
        case noAnswer(verb: String)
        /// The app says it never started the request and never will.
        case notStarted
        /// The app replied, but either declined the request or the reply
        /// couldn't be decoded.
        case requestFailed(String)
        /// The app replied with `XPCTerminationSignal.appTerminating`
        /// before quitting (#0272 item 4) — distinguished from `unreachable`
        /// (a raw connection drop) and `requestFailed` (an ordinary
        /// declined request) so the CLI can report `XPCExitCode
        /// .sessionTerminated` (5) rather than either of those.
        case appTerminated
    }

    /// #1140. The app may just have been launched, so it gets the whole limit
    /// to start.
    static func sessionNew(endpoint: NSXPCListenerEndpoint, path: String, timeout: TimeInterval = 15) -> Outcome<SessionNewReply> {
        let requestPayload = try? JSONEncoder().encode(SessionNewRequest(path: path))
        return perform(verb: XPCVerb.sessionNew, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, startLimit: timeout, logLabel: "sessionNew")
    }

    static func status(endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<StatusPayload> {
        let outcome: Outcome<StatusPayload> = perform(verb: XPCVerb.status, requestPayload: nil, endpoint: endpoint, timeout: timeout, logLabel: "status")
        if case .success(let payload) = outcome {
            logger.info("status -> pid=\(payload.pid, privacy: .public) windows=\(payload.windowCount, privacy: .public) sessions=\(payload.sessionCount, privacy: .public)")
        }
        return outcome
    }


    /// #0274. `list` always reports the full topology; the CLI's
    /// `--json`/plain-text filtering happens client-side.
    static func list(endpoint: NSXPCListenerEndpoint, request: ListRequest, timeout: TimeInterval) -> Outcome<TopologyPayload> {
        let requestPayload = try? JSONEncoder().encode(request)
        let outcome: Outcome<TopologyPayload> = perform(verb: XPCVerb.list, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "list")
        // Counts only, never paths/titles — matches #0271's reviewed
        // "no user paths" logging discipline; topology payloads carry cwds
        // and titles that status's counts-only payload never did.
        if case .success(let payload) = outcome {
            logger.info("list -> windows=\(payload.windows.count, privacy: .public) sessions=\(payload.windows.reduce(0) { $0 + $1.sessions.count }, privacy: .public)")
        }
        return outcome
    }

    /// #0274. `sessionID == nil` asks the app to resolve the focused
    /// session (see `AppStateStore.sessionInfoPayload(sessionID:)`).
    static func sessionInfo(endpoint: NSXPCListenerEndpoint, sessionID: UUID?, includeDimensions: Bool, timeout: TimeInterval) -> Outcome<TopologySessionPayload> {
        let requestPayload = try? JSONEncoder().encode(SessionInfoRequest(sessionID: sessionID, includeDimensions: includeDimensions))
        let outcome: Outcome<TopologySessionPayload> = perform(verb: XPCVerb.sessionInfo, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "sessionInfo")
        // The session id alone, not its name/path — same "no user paths" rule.
        if case .success(let payload) = outcome {
            logger.info("sessionInfo -> session=\(payload.id, privacy: .public) panes=\(payload.allPanes.count, privacy: .public)")
        }
        return outcome
    }

    /// #0282. The first *mutating* call this dance drives — the app either
    /// splits the target pane and replies with its new id, or reports a
    /// failure (unknown/stale `paneID`, no pane to target) via
    /// `.requestFailed`, which the CLI turns into exit `4`.
    static func paneSplit(
        endpoint: NSXPCListenerEndpoint,
        paneID: UUID?,
        direction: TopologySplitDirection,
        command: String?,
        workingDirectory: String? = nil,
        kind: PaneContentKind? = nil,
        viewOptions: [String: String]? = nil,
        unique: Bool? = nil,
        wait: Bool? = nil,
        waitTimeoutSeconds: Double? = nil,
        notify: Bool? = nil,
        server: String? = nil,
        timeout: TimeInterval
    ) -> Outcome<PaneSplitReply> {
        let requestPayload = try? JSONEncoder().encode(PaneSplitRequest(paneID: paneID, direction: direction, command: command, workingDirectory: workingDirectory, kind: kind, viewOptions: viewOptions, unique: unique, wait: wait, waitTimeoutSeconds: waitTimeoutSeconds, notify: notify, server: server))
        let outcome: Outcome<PaneSplitReply> = perform(verb: XPCVerb.paneSplit, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "paneSplit")
        if case .success(let payload) = outcome {
            logger.info("paneSplit -> pane=\(payload.paneID, privacy: .public)")
        }
        return outcome
    }

    /// #0381. Reuses #0282/#0283/#0284's mutating-verb dance. The app
    /// either selects the target session and activates its window, or
    /// reports a failure (unknown/stale `sessionID`, no session to target)
    /// via `.requestFailed`, which the CLI turns into exit `4`.
    static func sessionFocus(
        endpoint: NSXPCListenerEndpoint,
        sessionID: UUID?,
        timeout: TimeInterval
    ) -> Outcome<SessionFocusReply> {
        let requestPayload = try? JSONEncoder().encode(SessionFocusRequest(sessionID: sessionID))
        let outcome: Outcome<SessionFocusReply> = perform(verb: XPCVerb.sessionFocus, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "sessionFocus")
        if case .success = outcome {
            logger.info("sessionFocus -> session=\(sessionID?.uuidString ?? "<focused>", privacy: .public)")
        }
        return outcome
    }

    /// #0381. Reuses the same mutating-verb dance. The app either focuses
    /// the target pane (selecting its owning session, activating its
    /// window, and leaving its active tab unchanged) or reports a failure
    /// (unknown/stale `paneID`, no pane to target) via `.requestFailed`,
    /// which the CLI turns into exit `4`.
    static func paneFocus(
        endpoint: NSXPCListenerEndpoint,
        paneID: UUID?,
        timeout: TimeInterval
    ) -> Outcome<PaneFocusReply> {
        let requestPayload = try? JSONEncoder().encode(PaneFocusRequest(paneID: paneID))
        let outcome: Outcome<PaneFocusReply> = perform(verb: XPCVerb.paneFocus, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "paneFocus")
        if case .success = outcome {
            logger.info("paneFocus -> pane=\(paneID?.uuidString ?? "<focused>", privacy: .public)")
        }
        return outcome
    }

    /// Opens a terminal Tab; a failure reply (unknown or non-terminal
    /// Pane, no Pane to target) is `.requestFailed`, exit `4`.
    static func tabNew(
        endpoint: NSXPCListenerEndpoint,
        request: TabNewRequest,
        timeout: TimeInterval
    ) -> Outcome<TabNewReply> {
        let requestPayload = try? JSONEncoder().encode(request)
        return perform(verb: XPCVerb.tabNew, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "tabNew")
    }

    /// #0381. Reuses the same mutating-verb dance. The app either selects
    /// the target tab (if not already selected), focuses its containing
    /// pane, and activates the session/window, or reports a failure
    /// (unknown/stale `tabID`, no tab to target) via `.requestFailed`,
    /// which the CLI turns into exit `4`.
    static func tabFocus(
        endpoint: NSXPCListenerEndpoint,
        tabID: UUID?,
        timeout: TimeInterval
    ) -> Outcome<TabFocusReply> {
        let requestPayload = try? JSONEncoder().encode(TabFocusRequest(tabID: tabID))
        let outcome: Outcome<TabFocusReply> = perform(verb: XPCVerb.tabFocus, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "tabFocus")
        if case .success = outcome {
            logger.info("tabFocus -> tab=\(tabID?.uuidString ?? "<focused>", privacy: .public)")
        }
        return outcome
    }

    /// #0567. The app sets, replaces or cancels the target Session's
    /// Reminder, or reports a failure (unknown/stale `sessionID`, no session
    /// to target, an out-of-range time) via `.requestFailed` (exit `4`).
    static func sessionRemind(
        endpoint: NSXPCListenerEndpoint,
        request: SessionRemindRequest,
        timeout: TimeInterval
    ) -> Outcome<SessionRemindReply> {
        let requestPayload = try? JSONEncoder().encode(request)
        let outcome: Outcome<SessionRemindReply> = perform(verb: XPCVerb.sessionRemind, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "sessionRemind")
        if case .success(let reply) = outcome {
            logger.info("sessionRemind -> session=\(reply.sessionID.uuidString, privacy: .public)")
        }
        return outcome
    }

    /// #0382. Reuses the same mutating-verb dance. The app either hides the
    /// target pane (idempotent — already-hidden succeeds quietly) or
    /// reports a failure (unknown/stale `paneID`, no pane to target, or a
    /// refusal to hide a session's last visible pane) via
    /// `.requestFailed`, which the CLI turns into exit `4`.
    static func paneHide(
        endpoint: NSXPCListenerEndpoint,
        paneID: UUID?,
        timeout: TimeInterval
    ) -> Outcome<PaneHideReply> {
        let requestPayload = try? JSONEncoder().encode(PaneHideRequest(paneID: paneID))
        let outcome: Outcome<PaneHideReply> = perform(verb: XPCVerb.paneHide, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "paneHide")
        if case .success = outcome {
            logger.info("paneHide -> pane=\(paneID?.uuidString ?? "<focused>", privacy: .public)")
        }
        return outcome
    }

    /// #0382. Reuses the same mutating-verb dance. Unlike every other
    /// targeted verb, `paneID` is never optional — this verb has no
    /// fallback target (#0257: a hidden pane has no shell to run `batty`
    /// from). The app either shows the target pane (idempotent —
    /// already-visible succeeds quietly) or reports a failure
    /// (unknown/stale `paneID`) via `.requestFailed`, which the CLI turns
    /// into exit `4`.
    static func paneShow(
        endpoint: NSXPCListenerEndpoint,
        paneID: UUID,
        timeout: TimeInterval
    ) -> Outcome<PaneShowReply> {
        let requestPayload = try? JSONEncoder().encode(PaneShowRequest(paneID: paneID))
        let outcome: Outcome<PaneShowReply> = perform(verb: XPCVerb.paneShow, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "paneShow")
        if case .success = outcome {
            logger.info("paneShow -> pane=\(paneID, privacy: .public)")
        }
        return outcome
    }

    /// #0477. No request payload.
    static func projectList(endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<ProjectListReply> {
        let outcome: Outcome<ProjectListReply> = perform(verb: XPCVerb.projectList, requestPayload: nil, endpoint: endpoint, timeout: timeout, logLabel: "projectList")
        if case .success(let reply) = outcome {
            logger.info("projectList -> projects=\(reply.projects.count, privacy: .public)")
        }
        return outcome
    }

    /// #0477. The app holds its reply while the user answers a startup-command
    /// trust sheet, so callers pass a `timeout` longer than
    /// `ProjectOpenRequest.confirmationBoundSeconds`.
    static func projectOpen(endpoint: NSXPCListenerEndpoint, name: String, openNew: Bool, server: String? = nil, timeout: TimeInterval) -> Outcome<ProjectOpenReply> {
        let requestPayload = try? JSONEncoder().encode(ProjectOpenRequest(name: name, openNew: openNew, server: server))
        let outcome: Outcome<ProjectOpenReply> = perform(verb: XPCVerb.projectOpen, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "projectOpen")
        if case .success(let reply) = outcome {
            logger.info("projectOpen -> status=\(reply.status.rawValue, privacy: .public) created=\(reply.created, privacy: .public)")
        }
        return outcome
    }

    /// #0700. Read-only.
    static func backgroundList(endpoint: NSXPCListenerEndpoint, request: BackgroundListRequest, timeout: TimeInterval) -> Outcome<BackgroundListReply> {
        let requestPayload = try? JSONEncoder().encode(request)
        let outcome: Outcome<BackgroundListReply> = perform(verb: XPCVerb.backgroundList, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: "backgroundList")
        if case .success(let reply) = outcome {
            logger.info("backgroundList -> images=\(reply.images.count, privacy: .public)")
        }
        return outcome
    }

    /// #0700: `projectCreate` or `projectEdit`. A hosted image may be
    /// downloaded first, so callers pass `ProjectWriteRequest.timeoutSeconds`.
    static func projectWrite(verb: String, request: ProjectWriteRequest, endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<ProjectWriteReply> {
        let requestPayload = try? JSONEncoder().encode(request)
        let outcome: Outcome<ProjectWriteReply> = perform(verb: verb, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: verb)
        if case .success(let reply) = outcome {
            logger.info("\(verb, privacy: .public) -> project=\(reply.id, privacy: .public) created=\(reply.created, privacy: .public)")
        }
        return outcome
    }

    /// The four `server` verbs (#0648) share one reply type.
    static func server(verb: String, request: some Encodable, endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<ServerReply> {
        let requestPayload = try? JSONEncoder().encode(request)
        let outcome: Outcome<ServerReply> = perform(verb: verb, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, logLabel: verb)
        if case .success(let reply) = outcome {
            logger.info("\(verb, privacy: .public) -> server=\(reply.serverID, privacy: .public) state=\(reply.state.rawValue, privacy: .public)")
        }
        return outcome
    }

    static func serverWait(request: ServerWaitRequest, endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<ServerWaitReply> {
        perform(verb: XPCVerb.serverWait, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: XPCVerb.serverWait)
    }

    static func serverList(endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<ServerListReply> {
        perform(verb: XPCVerb.serverList, requestPayload: nil, endpoint: endpoint, timeout: timeout, logLabel: XPCVerb.serverList)
    }

    static func perform<Payload: Decodable & Sendable>(
        verb: String,
        requestPayload: Data?,
        endpoint: NSXPCListenerEndpoint,
        timeout: TimeInterval,
        startLimit: TimeInterval = startLimit,
        logLabel: String
    ) -> Outcome<Payload> {
        switch exchange(verb: verb, requestPayload: requestPayload, endpoint: endpoint, timeout: timeout, startLimit: startLimit, logLabel: logLabel) {
        case .success(let response):
            return decode(response, logLabel: logLabel)
        case .unreachable:
            return .unreachable
        case .requestFailed(let message):
            return .requestFailed(message)
        case .appTerminated:
            return .appTerminated
        case .noAnswer(let verb):
            return .noAnswer(verb: verb)
        case .notStarted:
            return .notStarted
        }
    }

    /// `perform`'s reply handling, for a caller that already holds the raw
    /// response (the `remote` verbs read a failure's payload first).
    static func decode<Payload: Decodable & Sendable>(_ response: XPCResponse, logLabel: String) -> Outcome<Payload> {
        guard response.ok, let payloadData = response.payload,
              let payload = try? JSONDecoder().decode(Payload.self, from: payloadData)
        else {
            if response.error == XPCTerminationSignal.appTerminating {
                logger.notice("\(logLabel, privacy: .public): app terminating mid-request")
                return .appTerminated
            }
            if response.error == XPCNotStartedSignal.busy {
                logger.notice("\(logLabel, privacy: .public): app busy; nothing was done")
                return .notStarted
            }
            logger.error("\(logLabel, privacy: .public): app reported failure — \(response.error ?? "<none>", privacy: .public)")
            return .requestFailed(response.error ?? "app reported failure")
        }
        return .success(payload)
    }

    /// The most a request may wait for a busy app before it starts, also for
    /// a verb with a long limit.
    static let startLimit: TimeInterval = 10
    /// How much longer than the verb's limit `batty` listens, so that the
    /// app's "not started" can still arrive.
    static let replyGrace: TimeInterval = 1

    static func startBy(timeout: TimeInterval, limit: TimeInterval = startLimit, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
        now + UInt64(max(0, min(timeout, limit)) * 1_000_000_000)
    }

    /// Interrupted (4097) and an unreadable reply come after the request was
    /// sent. An invalid connection (4099) never took it.
    static func isLostAfterSending(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && [NSXPCConnectionInterrupted, NSXPCConnectionReplyInvalid].contains(error.code)
    }

    /// One request and its raw reply envelope.
    static func exchange(
        verb: String,
        requestPayload: Data?,
        endpoint: NSXPCListenerEndpoint,
        timeout: TimeInterval,
        grace: TimeInterval = replyGrace,
        startLimit: TimeInterval = startLimit,
        logLabel: String
    ) -> Outcome<XPCResponse> {
        let once = XPCOnce<Outcome<XPCResponse>>(defaultValue: .noAnswer(verb: verb))
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = XPCInterfaces.appService
        // #0278: `endpoint` is data the broker handed back, not something
        // launchd vouches for — validate the peer here even though the
        // broker connection that fetched it was already validated.
        OutgoingCodeSigningEnforcement.apply(to: connection, context: "CLI→app")
        connection.interruptionHandler = { @Sendable in
            logger.notice("\(logLabel, privacy: .public): app connection interrupted")
            once.finish(.noAnswer(verb: verb))
        }
        connection.invalidationHandler = { @Sendable in
            logger.notice("\(logLabel, privacy: .public): app connection invalidated")
            once.finish(.unreachable)
        }
        connection.resume()

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
            logger.error("\(logLabel, privacy: .public): app unreachable — \(error.localizedDescription, privacy: .public)")
            once.finish(isLostAfterSending(error) ? .noAnswer(verb: verb) : .unreachable)
        }) as? AppServiceProtocol else {
            logger.error("\(logLabel, privacy: .public): failed to obtain app proxy")
            connection.invalidate()
            return .unreachable
        }

        guard let requestData = try? JSONEncoder().encode(XPCRequest(verb: verb, payload: requestPayload, startBy: startBy(timeout: timeout, limit: startLimit))) else {
            logger.error("\(logLabel, privacy: .public): failed to encode request")
            connection.invalidate()
            return .requestFailed("failed to encode request")
        }

        proxy.perform(requestData) { @Sendable data in
            guard let response = try? JSONDecoder().decode(XPCResponse.self, from: data) else {
                logger.error("\(logLabel, privacy: .public): malformed response")
                once.finish(.requestFailed("malformed response"))
                return
            }
            once.finish(.success(response))
        }

        let outcome = once.wait(timeout: timeout + grace)
        connection.invalidate()
        return outcome
    }

    // MARK: - Bell Feed and mute (#0704)

    static func bellList(endpoint: NSXPCListenerEndpoint, request: BellListRequest, timeout: TimeInterval) -> Outcome<BellListReply> {
        perform(verb: XPCVerb.bellList, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "bellList")
    }

    static func bellClear(endpoint: NSXPCListenerEndpoint, request: BellClearRequest, timeout: TimeInterval) -> Outcome<BellClearReply> {
        perform(verb: XPCVerb.bellClear, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "bellClear")
    }

    static func bellJump(endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<BellJumpReply> {
        perform(verb: XPCVerb.bellJump, requestPayload: nil, endpoint: endpoint, timeout: timeout, logLabel: "bellJump")
    }

    static func paneWait(endpoint: NSXPCListenerEndpoint, request: PaneWaitRequest, timeout: TimeInterval) -> Outcome<PaneWaitReply> {
        perform(verb: XPCVerb.paneWait, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "paneWait")
    }

    static func paneState(endpoint: NSXPCListenerEndpoint, request: PaneStateRequest, timeout: TimeInterval) -> Outcome<PaneStateReply> {
        perform(verb: XPCVerb.paneState, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "paneState")
    }

    static func paneOutput(endpoint: NSXPCListenerEndpoint, request: PaneOutputRequest, timeout: TimeInterval) -> Outcome<PaneOutputReply> {
        perform(verb: XPCVerb.paneOutput, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "paneOutput")
    }

    static func sessionMute(endpoint: NSXPCListenerEndpoint, request: SessionMuteRequest, timeout: TimeInterval) -> Outcome<SessionMuteReply> {
        perform(verb: XPCVerb.sessionMute, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: "sessionMute")
    }
}
