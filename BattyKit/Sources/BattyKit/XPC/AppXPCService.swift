// AppXPCService.swift

import BattyChannelCore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppXPCService")

/// Exported over the app's anonymous XPC listener once a CLI connects
/// directly (#0271) — the broker is out of the path from here.
///
/// Must be `nonisolated final class`, not `@MainActor`, for the same reason
/// `Broker` (`BattyKit/Sources/BattyBroker/Broker.swift`) is: XPC invokes
/// exported-object methods on its own queues regardless of the class's
/// declared isolation. A `@MainActor` class's *conformance* to
/// `AppServiceProtocol` would still compile; the failure surfaces where
/// that conformance is *used*, at `newConnection.exportedObject =
/// exportedObject as any AppServiceProtocol` in
/// `AppXPCListenerDelegate.swift` (see #0269 Gotchas).
nonisolated final class AppXPCService: NSObject, AppServiceProtocol, Sendable {
    /// In-flight `perform` reply closures, so `shutdown()` can answer any
    /// still-outstanding call with `XPCTerminationSignal.appTerminating`
    /// before the process quits (#0272 item 4) instead of letting the
    /// connection teardown answer for it with an indistinguishable drop.
    private let pendingRequests = PendingRequestRegistry()

    /// The store every verb acts on, read through this provider so a test
    /// can supply its own store.
    private let storeProvider: @MainActor @Sendable () -> AppStateStore
    private let clock: any SchedulingClock
    /// Ends a `--wait` when its CLI's connection goes away.
    private let connectionRegistry: AppXPCConnectionRegistry?
    private let resolvedShell: @MainActor @Sendable () -> String
    private let commandWaitTab: @MainActor @Sendable (TabRuntime) -> any CommandWaitTab
    /// The clock of `XPCRequest.startBy`.
    private let uptime: @Sendable () -> UInt64
    /// Returns once a new Session has a window to go to.
    private let windowReady: @MainActor @Sendable (AppStateStore) async -> Void

    init(
        store: @escaping @MainActor @Sendable () -> AppStateStore = { AppStateStore.shared },
        clock: any SchedulingClock = SystemClock(),
        connectionRegistry: AppXPCConnectionRegistry? = nil,
        resolvedShell: @escaping @MainActor @Sendable () -> String = { SettingsPreference.resolvedShell() },
        commandWaitTab: @escaping @MainActor @Sendable (TabRuntime) -> any CommandWaitTab = { TabRuntimeCommandWaitTab(tab: $0) },
        uptime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        windowReady: @escaping @MainActor @Sendable (AppStateStore) async -> Void = { await $0.contentWindowRegistered() }
    ) {
        self.windowReady = windowReady
        self.uptime = uptime
        self.storeProvider = store
        self.clock = clock
        self.connectionRegistry = connectionRegistry
        self.resolvedShell = resolvedShell
        self.commandWaitTab = commandWaitTab
        super.init()
    }

    // Active watch subscription tracking. Only one is registered per connection at a time,
    // replaced on each new `watch` call. Cleaned up by AppEventWatcher when the subscription
    // ID is revoked (in shutdown or on connection teardown).

    func ping(reply: @escaping @Sendable (String) -> Void) {
        let description = "pid \(ProcessInfo.processInfo.processIdentifier)"
        logger.info("ping -> \(description, privacy: .public)")
        reply(description)
    }

    func perform(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        perform(request, connectionID: NSXPCConnection.current().map(ObjectIdentifier.init), reply: reply)
    }

    func perform(_ request: Data, connectionID: ObjectIdentifier?, reply: @escaping @Sendable (Data) -> Void) {
        guard let decoded = try? JSONDecoder().decode(XPCRequest.self, from: request) else {
            logger.error("perform: failed to decode request")
            reply(Self.encode(XPCResponse(ok: false, error: "malformed request")))
            return
        }
        // `watch` has no work to do twice and stays open.
        if decoded.verb == XPCVerb.watch {
            _ = pendingRequests.register(reply)
            watch(request, reply: reply)
            return
        }
        let requestID = pendingRequests.register(reply, startBy: decoded.startBy)
        watchOver(requestID, startBy: decoded.startBy, connectionID: connectionID)
        Task { @MainActor in
            if decoded.verb == XPCVerb.sessionNew, let refusal = await self.prepareNewSession(decoded.payload) {
                self.pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                return
            }
            guard self.pendingRequests.claim(requestID, now: self.uptime()) else {
                self.pendingRequests.withdraw(requestID, with: Self.notStartedReply)
                return
            }
            self.dispatch(decoded, requestID: requestID, connectionID: connectionID)
        }
    }

    /// What a new Session needs before its request may start, so that a
    /// launch or a disk that takes too long ends with nothing opened. Returns
    /// why the folder can't be opened, or nil.
    @MainActor
    private func prepareNewSession(_ payload: Data?) async -> String? {
        guard let request = Self.sessionNewRequest(payload) else { return "malformed session new request" }
        let path = request.path
        let isFolder = await Task.detached {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }.value
        guard path.hasPrefix("/"), isFolder else { return "not a directory: \(path)" }
        await windowReady(storeProvider())
        return nil
    }

    private static func sessionNewRequest(_ payload: Data?) -> SessionNewRequest? {
        payload.flatMap { try? JSONDecoder().decode(SessionNewRequest.self, from: $0) }
    }

    @MainActor
    private static func sessionNewResponse(payload: Data?, store: AppStateStore) -> XPCResponse {
        guard let request = sessionNewRequest(payload) else { return XPCResponse(ok: false, error: "malformed session new request") }
        guard let reply = store.newSessionForXPC(path: request.path), let data = try? JSONEncoder().encode(reply) else {
            return XPCResponse(ok: false, error: "no window for the new session")
        }
        logger.info("perform sessionNew -> session=\(reply.sessionID, privacy: .public)")
        return XPCResponse(ok: true, payload: data)
    }

    private static let notStartedReply = encode(XPCResponse(ok: false, error: XPCNotStartedSignal.busy))

    /// Takes the request back, unless it has started, at its deadline or once
    /// its connection ends. Runs off the main actor, so a frozen app can
    /// still say that it did nothing.
    private func watchOver(_ requestID: UUID, startBy: UInt64?, connectionID: ObjectIdentifier?) {
        let timer = startBy.map { startBy in
            let now = uptime()
            let left = Duration.nanoseconds(startBy > now ? Int64(clamping: startBy - now) : 0)
            return Task.detached { [clock, pendingRequests] in
                await clock.sleepStrictly(for: left)
                guard !Task.isCancelled else { return }
                if pendingRequests.withdraw(requestID, with: Self.notStartedReply) {
                    logger.notice("perform: request not started in time; withdrawn")
                }
            }
        }
        var token: UUID?
        if let connectionID, let connectionRegistry {
            token = connectionRegistry.onUnregister(id: connectionID) { [pendingRequests] in
                if pendingRequests.withdraw(requestID, with: Self.notStartedReply) {
                    logger.notice("perform: client gone before its request started; withdrawn")
                }
            }
        }
        pendingRequests.stopWatching(requestID) { [connectionRegistry, token] in
            timer?.cancel()
            if let connectionID, let token { connectionRegistry?.removeUnregisterHandler(id: connectionID, token: token) }
        }
    }

    /// Does a claimed request's work. Only `perform` calls it.
    @MainActor
    private func dispatch(_ decoded: XPCRequest, requestID: UUID, connectionID: ObjectIdentifier?) {
        if Self.isCommandWait(decoded) {
            startCommandWait(decoded, requestID: requestID, connectionID: connectionID)
            return
        }
        switch decoded.verb {
        case XPCVerb.status:
            // The store is MainActor-isolated; hop in rather than
            // touching it from XPC's queue. The reply block is @Sendable, so
            // calling it from inside this Task is fine — it doesn't need to
            // happen synchronously with `perform`'s own call. Replying goes
            // through `pendingRequests.resolve`, not the closure directly,
            // so a `shutdown()` racing this Task can never double-reply —
            // whichever of the two calls `resolve` first wins, the other's
            // call is a no-op (see `PendingRequestRegistry`).
            Task { @MainActor [pendingRequests, storeProvider] in
                let payload = storeProvider().statusPayload()
                guard let payloadData = try? JSONEncoder().encode(payload) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode status payload")))
                    return
                }
                logger.info("perform status -> pid=\(payload.pid, privacy: .public) windows=\(payload.windowCount, privacy: .public) sessions=\(payload.sessionCount, privacy: .public) tabs=\(payload.tabCount, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: payloadData)))
            }
        


    case XPCVerb.list:
            Task { @MainActor [pendingRequests, storeProvider] in
                let request = decoded.payload.flatMap { try? JSONDecoder().decode(ListRequest.self, from: $0) }
                let payload = await storeProvider().topology(for: request)
                guard let payloadData = try? JSONEncoder().encode(payload) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode topology payload")))
                    return
                }
                logger.info("perform list -> windows=\(payload.windows.count, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: payloadData)))
            }



        


    case XPCVerb.sessionInfo:
            Task { @MainActor [pendingRequests, storeProvider] in
                // A missing or undecodable request payload is treated the
                // same as an explicit `sessionID: nil` — both mean "no
                // target given, fall back to the focused session."
                let request = decoded.payload.flatMap { try? JSONDecoder().decode(SessionInfoRequest.self, from: $0) }
                let sessionID = request?.sessionID
                let includeDimensions = request?.includeDimensions ?? false
                let store = storeProvider()
                await store.settleFolderTitles()
                guard let payload = store.sessionInfoPayload(sessionID: sessionID, includeDimensions: includeDimensions) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "session not found")))
                    return
                }
                guard let payloadData = try? JSONEncoder().encode(payload) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode session payload")))
                    return
                }
                logger.info("perform sessionInfo -> session=\(payload.id, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: payloadData)))
            }



        case XPCVerb.paneSplit:
            Task { @MainActor [pendingRequests, storeProvider] in
                let store = storeProvider()
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(PaneSplitRequest.self, from: payloadData)
                else {
                    logger.error("perform paneSplit: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed pane split request")))
                    return
                }
                if let refusal = LaunchCommandRule.refusal(request.command) {
                    logger.error("perform paneSplit: refusing a multi-line command")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                    return
                }
                // A missing/nil paneID means "no explicit target" — same
                // fallback tier as sessionInfo's nil sessionID, one level
                // down (the target session's focused pane rather than the
                // focused session itself).
                guard let targetPaneID = request.paneID ?? store.focusedPaneIDFallback() else {
                    logger.error("perform paneSplit: no pane to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no pane to split")))
                    return
                }
                let direction = SplitDirection(rawValue: request.direction.rawValue) ?? .horizontal
                let kind = request.kind ?? .terminal
                if let refusal = Self.unavailableKindRefusal(kind, flags: store.featureFlags)
                    ?? Self.logsOptionsRefusal(kind: kind, viewOptions: request.viewOptions) {
                    logger.error("perform paneSplit: refused: \(refusal, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                    return
                }
                if request.notify == true, let refusal = Self.commandNotifyRefusal(command: request.command, kind: kind) {
                    logger.error("perform paneSplit: refused: \(refusal, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                    return
                }
                var paneSource = PaneSource.thisMac
                if let typedServer = request.server {
                    if let refusal = Self.serverRefusal(kind: kind, viewOptions: request.viewOptions) {
                        logger.error("perform paneSplit: refused: \(refusal, privacy: .public)")
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                        return
                    }
                    switch await store.resolveViewServer(named: typedServer) {
                    case .success(let server):
                        paneSource = .server(server)
                    case .failure(let refusal):
                        logger.notice("perform paneSplit: --server refused: \(refusal.message, privacy: .public)")
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal.message)))
                        return
                    }
                }
                // #0383: `--unique` find-or-create. `findUniquePane` itself
                // guards `kind != .terminal` (there is no sensible "the
                // terminal Pane" to find) — the CLI also rejects `--unique`
                // without a non-terminal `--view` client-side, but the
                // invariant lives on the function that can violate it, not
                // duplicated here.
                // Each kind reads its own key out of the same generic bag
                // (#0304's shared-wire-shape decision) — `path` only
                // matters inside `.gitStatus`'s own construction path,
                // `pid` only inside `.processStatus`'s; neither is read
                // or validated against the other's kind here (the CLI
                // already rejected the mismatched combination client-side).
                let path = request.viewOptions?["path"]
                let processStatusPid = request.viewOptions?["pid"].flatMap { Int32($0) }
                // The source the split builds, after inheritance, so a plain
                // `--unique` view from a remote Tab matches the server Pane it
                // built before.
                let effectiveSource = store.effectiveSplitSource(paneID: targetPaneID, kind: kind, path: path, processStatusPid: processStatusPid, source: paneSource)
                if request.unique == true,
                   let existingPaneID = store.findUniquePane(paneID: targetPaneID, kind: kind, source: effectiveSource) {
                    guard let replyData = try? JSONEncoder().encode(PaneSplitReply(paneID: existingPaneID, created: false, server: effectiveSource.server?.name)) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane split reply")))
                        return
                    }
                    logger.info("perform paneSplit -> unique match, pane=\(existingPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                    return
                }
                let logsSettings = Self.logsSettings(kind: kind, viewOptions: request.viewOptions)
                guard let newPaneID = store.splitPane(id: targetPaneID, direction: direction, command: request.command, notifyOnExit: request.notify == true, workingDirectory: request.workingDirectory, kind: kind, processStatusPid: processStatusPid, path: path, logsSettings: logsSettings, source: paneSource, keepsFocus: kind != .terminal, openedByAgent: true) else {
                    logger.error("perform paneSplit: unknown pane id \(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown pane id")))
                    return
                }
                guard let replyData = try? JSONEncoder().encode(PaneSplitReply(paneID: newPaneID, created: true, tabID: kind == .terminal ? store.terminalPane(id: newPaneID)?.tabs.first?.id : nil, server: effectiveSource.server?.name)) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane split reply")))
                    return
                }
                logger.info("perform paneSplit -> pane=\(newPaneID, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
            }
        case XPCVerb.paneClose:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(PaneCloseRequest.self, from: payloadData)
                else {
                    logger.error("perform paneClose: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed pane close request")))
                    return
                }
                guard let targetPaneID = request.paneID ?? storeProvider().focusedPaneIDFallback() else {
                    logger.error("perform paneClose: no pane to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no pane to close")))
                    return
                }
                switch storeProvider().paneCloseForXPC(id: targetPaneID, force: request.force ?? false) {
                case .success(let reply):
                    guard let replyData = try? JSONEncoder().encode(reply) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane close reply")))
                        return
                    }
                    logger.info("perform paneClose -> pane=\(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .failure(let message):
                    logger.notice("perform paneClose: refused pane=\(targetPaneID, privacy: .public) reason=\(message, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: message)))
                }
            }
        case XPCVerb.notify:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(NotifyRequest.self, from: payloadData)
                else {
                    logger.error("perform notify: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed notify request")))
                    return
                }
                guard let targetTabID = request.tabID ?? storeProvider().terminalTabIDFallback() else {
                    logger.error("perform notify: no tab to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no tab to target")))
                    return
                }
                switch storeProvider().recordCLINotification(tabID: targetTabID, title: request.title, body: request.body, playSound: request.sound) {
                case .posted(let reply):
                    guard let replyData = try? JSONEncoder().encode(reply) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode notify reply")))
                        return
                    }
                    logger.info("perform notify -> tab=\(targetTabID, privacy: .public) result=\(reply.result?.rawValue ?? "-", privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownTab:
                    logger.error("perform notify: unknown tab id \(targetTabID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown tab id")))
                }
            }
        case XPCVerb.sessionFocus:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(SessionFocusRequest.self, from: payloadData)
                else {
                    logger.error("perform sessionFocus: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed session focus request")))
                    return
                }
                guard let targetSessionID = request.sessionID ?? storeProvider().focusedSessionIDFallback() else {
                    logger.error("perform sessionFocus: no session to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no session to target")))
                    return
                }
                switch storeProvider().focusSessionForXPC(id: targetSessionID) {
                case .focused:
                    guard let replyData = try? JSONEncoder().encode(SessionFocusReply()) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode session focus reply")))
                        return
                    }
                    logger.info("perform sessionFocus -> session=\(targetSessionID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownSession:
                    logger.error("perform sessionFocus: unknown session id \(targetSessionID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown session id")))
                }
            }
        case XPCVerb.paneFocus:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(PaneFocusRequest.self, from: payloadData)
                else {
                    logger.error("perform paneFocus: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed pane focus request")))
                    return
                }
                guard let targetPaneID = request.paneID ?? storeProvider().focusedPaneIDFallback() else {
                    logger.error("perform paneFocus: no pane to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no pane to target")))
                    return
                }
                switch storeProvider().focusPaneForXPC(id: targetPaneID) {
                case .focused:
                    guard let replyData = try? JSONEncoder().encode(PaneFocusReply()) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane focus reply")))
                        return
                    }
                    logger.info("perform paneFocus -> pane=\(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownPane:
                    logger.error("perform paneFocus: unknown pane id \(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown pane id")))
                }
            }
        case XPCVerb.tabNew:
            Task { @MainActor [pendingRequests, storeProvider] in
                let store = storeProvider()
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(TabNewRequest.self, from: payloadData)
                else {
                    logger.error("perform tabNew: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed tab new request")))
                    return
                }
                if let refusal = LaunchCommandRule.refusal(request.command) {
                    logger.error("perform tabNew: refusing a multi-line command")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                    return
                }
                if request.notify == true, let refusal = Self.commandNotifyRefusal(command: request.command, kind: .terminal) {
                    logger.error("perform tabNew: refused: \(refusal, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal)))
                    return
                }
                guard let targetPaneID = request.paneID ?? store.focusedPaneIDFallback() else {
                    logger.error("perform tabNew: no pane to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no pane to target")))
                    return
                }
                let outcome = store.newTabForXPC(
                    paneID: targetPaneID,
                    sourceTabID: request.sourceTabID,
                    command: request.command,
                    workingDirectory: request.workingDirectory,
                    background: request.background ?? false,
                    notifyOnExit: request.notify == true
                )
                switch outcome {
                case let .created(sessionID, paneID, tabID):
                    guard let replyData = try? JSONEncoder().encode(TabNewReply(sessionID: sessionID, paneID: paneID, tabID: tabID)) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode tab new reply")))
                        return
                    }
                    logger.info("perform tabNew -> pane=\(paneID, privacy: .public) tab=\(tabID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownPane:
                    logger.error("perform tabNew: unknown pane id \(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown pane id")))
                case .notTerminal:
                    logger.error("perform tabNew: pane \(targetPaneID, privacy: .public) is not a terminal pane")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "pane is not a terminal pane")))
                }
            }
        case XPCVerb.tabFocus:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(TabFocusRequest.self, from: payloadData)
                else {
                    logger.error("perform tabFocus: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed tab focus request")))
                    return
                }
                guard let targetTabID = request.tabID ?? storeProvider().terminalTabIDFallback() else {
                    logger.error("perform tabFocus: no tab to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no tab to target")))
                    return
                }
                switch storeProvider().focusTabForXPC(id: targetTabID) {
                case .focused:
                    guard let replyData = try? JSONEncoder().encode(TabFocusReply()) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode tab focus reply")))
                        return
                    }
                    logger.info("perform tabFocus -> tab=\(targetTabID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownTab:
                    logger.error("perform tabFocus: unknown tab id \(targetTabID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown tab id")))
                }
            }
        case XPCVerb.sessionClose:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(SessionCloseRequest.self, from: payloadData)
                else {
                    logger.error("perform sessionClose: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed session close request")))
                    return
                }
                guard let targetSessionID = request.sessionID ?? storeProvider().focusedSessionIDFallback() else {
                    logger.error("perform sessionClose: no session to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no session to target")))
                    return
                }
                switch storeProvider().sessionCloseForXPC(id: targetSessionID, force: request.force ?? false) {
                case .success(let reply):
                    guard let replyData = try? JSONEncoder().encode(reply) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode session close reply")))
                        return
                    }
                    logger.info("perform sessionClose -> session=\(targetSessionID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .failure(let message):
                    logger.notice("perform sessionClose: refused session=\(targetSessionID, privacy: .public) reason=\(message, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: message)))
                }
            }
        case XPCVerb.sessionRemind:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(SessionRemindRequest.self, from: payloadData)
                else {
                    logger.error("perform sessionRemind: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed session remind request")))
                    return
                }
                let reply: SessionRemindReply
                switch storeProvider().remindSessionForXPC(request) {
                case .set(let reminder, let sessionID):
                    reply = SessionRemindReply(sessionID: sessionID, reminder: reminder.topologyPayload(calendar: storeProvider().reminderScheduler.calendar))
                case .cancelled(let pending, let sessionID):
                    reply = SessionRemindReply(
                        sessionID: sessionID,
                        reminder: nil,
                        cancelled: pending != nil,
                        cancelledReminder: pending?.topologyPayload(calendar: storeProvider().reminderScheduler.calendar)
                    )
                case .unknownSession:
                    logger.error("perform sessionRemind: unknown session id")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown session id")))
                    return
                case .noSessionToTarget:
                    logger.error("perform sessionRemind: no session to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no session to target")))
                    return
                case .invalidSpec:
                    logger.error("perform sessionRemind: reminder time out of range")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "reminder time out of range")))
                    return
                }
                guard let replyData = try? JSONEncoder().encode(reply) else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode session remind reply")))
                    return
                }
                logger.info("perform sessionRemind -> session=\(reply.sessionID, privacy: .public) set=\(reply.reminder != nil, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
            }
        case XPCVerb.paneHide:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(PaneHideRequest.self, from: payloadData)
                else {
                    logger.error("perform paneHide: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed pane hide request")))
                    return
                }
                guard let targetPaneID = request.paneID ?? storeProvider().focusedPaneIDFallback() else {
                    logger.error("perform paneHide: no pane to target")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "no pane to target")))
                    return
                }
                switch storeProvider().hidePaneForXPC(id: targetPaneID) {
                case .hidden, .alreadyHidden:
                    guard let replyData = try? JSONEncoder().encode(PaneHideReply()) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane hide reply")))
                        return
                    }
                    logger.info("perform paneHide -> pane=\(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownPane:
                    logger.error("perform paneHide: unknown pane id \(targetPaneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown pane id")))
                case .refusedLastVisiblePane:
                    logger.notice("perform paneHide: refused pane=\(targetPaneID, privacy: .public) reason=last-visible-pane")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "refusing to hide the session's last visible pane")))
                }
            }
        case XPCVerb.paneShow:
            Task { @MainActor [pendingRequests, storeProvider] in
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(PaneShowRequest.self, from: payloadData)
                else {
                    logger.error("perform paneShow: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed pane show request")))
                    return
                }
                switch storeProvider().showPaneForXPC(id: request.paneID) {
                case .shown, .alreadyVisible:
                    guard let replyData = try? JSONEncoder().encode(PaneShowReply()) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode pane show reply")))
                        return
                    }
                    logger.info("perform paneShow -> pane=\(request.paneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .unknownPane:
                    logger.error("perform paneShow: unknown pane id \(request.paneID, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "unknown pane id")))
                }
            }

        case XPCVerb.projectList:
            Task { @MainActor [pendingRequests, storeProvider] in
                let store = storeProvider()
                if let problem = store.projectFileProblemForXPC() {
                    logger.error("perform projectList: \(problem, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: problem)))
                    return
                }
                let reply = store.projectListReplyForXPC()
                guard let replyData = try? JSONEncoder().encode(reply)
                else {
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to build project list")))
                    return
                }
                logger.info("perform projectList -> projects=\(reply.projects.count, privacy: .public)")
                pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
            }
        case XPCVerb.backgroundList:
            Task { @MainActor [pendingRequests, storeProvider] in
                let store = storeProvider()
                let request = decoded.payload.flatMap { try? JSONDecoder().decode(BackgroundListRequest.self, from: $0) } ?? BackgroundListRequest()
                switch await store.backgroundListForXPC(request) {
                case .success(let reply):
                    guard let replyData = try? JSONEncoder().encode(reply) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode background list reply")))
                        return
                    }
                    logger.info("perform backgroundList -> images=\(reply.images.count, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .failure(let message):
                    logger.error("perform backgroundList: \(message, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: message)))
                }
            }
        case XPCVerb.projectCreate, XPCVerb.projectEdit:
            let verb = decoded.verb
            Task { @MainActor [pendingRequests, storeProvider] in
                let store = storeProvider()
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(ProjectWriteRequest.self, from: payloadData)
                else {
                    logger.error("perform \(verb, privacy: .public): malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed project \(verb == XPCVerb.projectCreate ? "create" : "edit") request")))
                    return
                }
                let result = verb == XPCVerb.projectCreate
                    ? await store.createProjectForXPC(request)
                    : await store.editProjectForXPC(request)
                switch result {
                case .success(let reply):
                    guard let replyData = try? JSONEncoder().encode(reply) else {
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode project write reply")))
                        return
                    }
                    logger.info("perform \(verb, privacy: .public) -> project=\(reply.id, privacy: .public) created=\(reply.created, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                case .failure(let message):
                    logger.error("perform \(verb, privacy: .public): \(message, privacy: .public)")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: message)))
                }
            }
        case XPCVerb.projectOpen:
            Task { @MainActor [pendingRequests, storeProvider, clock] in
                let store = storeProvider()
                guard let payloadData = decoded.payload,
                      let request = try? JSONDecoder().decode(ProjectOpenRequest.self, from: payloadData)
                else {
                    logger.error("perform projectOpen: malformed or missing request payload")
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "malformed project open request")))
                    return
                }
                // The caller waits a limited time for everything: the server's
                // name, the folders and each sheet. Then the open ends, so
                // that a later answer can't open a Project for a caller that
                // has been told it did not open. A CLI that is killed while
                // waiting leaves the sheet up until the same bound; the user's
                // consent still applies to whatever they answer. Resolving
                // first means the cancellation's own completion finds the
                // request already answered.
                let waiter = ProjectOpenWaiter(name: request.name)
                let failForTheLimit = {
                    waiter.end()
                    logger.error("perform projectOpen: not open within the limit; ending it")
                    let starting = waiter.openID.flatMap(store.serverStarting)
                    pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(
                        ok: false,
                        error: "\u{201C}\(waiter.name)\u{201D} didn\u{2019}t open within \(Int(ProjectOpenRequest.confirmationBoundSeconds)) seconds; "
                            + (starting.map { "it may still start on \($0), and opening it again shows it" } ?? "nothing was opened"))))
                }
                waiter.timeoutTask = Task { @MainActor in
                    await clock.sleep(for: .seconds(ProjectOpenRequest.confirmationBoundSeconds))
                    guard !Task.isCancelled, !waiter.isOver else { return }
                    if let openID = waiter.openID, store.finishAnsweredOpen(id: openID, wouldAsk: failForTheLimit) {
                        logger.notice("perform projectOpen: answered just before the limit; letting it finish")
                        await clock.sleep(for: .seconds(Self.answeredProjectOpenSeconds))
                        guard !Task.isCancelled, !waiter.isOver else { return }
                    }
                    if let openID = waiter.openID, store.isAskingAboutStartupCommands(openID: openID) {
                        waiter.isOver = true
                        logger.notice("perform projectOpen: trust sheet unanswered; withdrawing it")
                        let reply = ProjectOpenReply(status: .awaitingConfirmation, name: waiter.name, sessionID: nil, paneID: nil, created: false)
                        if let replyData = try? JSONEncoder().encode(reply) {
                            pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                        }
                    } else {
                        failForTheLimit()
                    }
                    if let openID = waiter.openID { store.cancelProjectOpen(id: openID) }
                }
                var server: RemoteServerRef?
                if let typed = request.server {
                    let found = await store.projectOpenServerForXPC(typed)
                    guard !waiter.isOver else {
                        store.lateProjectOpenObserver?()
                        return
                    }
                    switch found {
                    case .failure(let refusal):
                        waiter.end()
                        logger.error("perform projectOpen: \(refusal.message, privacy: .public)")
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: refusal.message)))
                        return
                    case .success(let found):
                        server = found
                    }
                }
                let opened = store.openProjectForXPC(name: request.name, openNew: request.openNew, server: server) { outcome in
                    waiter.end()
                    switch outcome {
                    case .opened(let reply):
                        guard let replyData = try? JSONEncoder().encode(reply) else {
                            pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: "failed to encode project open reply")))
                            return
                        }
                        logger.info("perform projectOpen -> session=\(reply.sessionID?.uuidString ?? "<none>", privacy: .public) created=\(reply.created, privacy: .public)")
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: true, payload: replyData)))
                    case .failed(let message):
                        logger.error("perform projectOpen: \(message, privacy: .public)")
                        pendingRequests.resolve(requestID, with: Self.encode(XPCResponse(ok: false, error: message)))
                    }
                }
                if let opened {
                    waiter.name = opened.projectName
                    waiter.openID = opened.openID
                }
            }

        case XPCVerb.sessionRename, XPCVerb.sessionSet, XPCVerb.tabRename, XPCVerb.tabClose, XPCVerb.reminderList, XPCVerb.reminderCancel, XPCVerb.backgroundApply:
            Task { @MainActor [pendingRequests, storeProvider] in
                pendingRequests.resolve(requestID, with: Self.encode(await Self.editVerbResponse(verb: decoded.verb, payload: decoded.payload, store: storeProvider())))
            }

        case XPCVerb.serverStart, XPCVerb.serverShare, XPCVerb.serverList, XPCVerb.serverUnshare, XPCVerb.serverStop, XPCVerb.serverRestart, XPCVerb.serverServe, XPCVerb.serverTailnet, XPCVerb.serverWait:
            Task { @MainActor [pendingRequests, storeProvider, clock] in
                let response = await Self.serverResponse(verb: decoded.verb, payload: decoded.payload, store: storeProvider(), clock: clock)
                pendingRequests.resolve(requestID, with: Self.encode(response))
            }

        case XPCVerb.sessionNew:
            pendingRequests.resolve(requestID, with: Self.encode(Self.sessionNewResponse(payload: decoded.payload, store: storeProvider())))

        case XPCVerb.paneState:
            Task { @MainActor [pendingRequests, storeProvider, clock] in
                pendingRequests.resolve(requestID, with: Self.encode(await Self.currentPaneStateResponse(payload: decoded.payload, store: storeProvider(), clock: clock)))
            }

        case XPCVerb.paneOutput:
            Task { @MainActor [pendingRequests, storeProvider] in
                pendingRequests.resolve(requestID, with: Self.encode(Self.paneOutputResponse(payload: decoded.payload, store: storeProvider())))
            }

        case XPCVerb.remoteServers, XPCVerb.remoteList, XPCVerb.remoteOutput, XPCVerb.remoteUsage, XPCVerb.remoteOpen, XPCVerb.remoteAttach, XPCVerb.remoteTerminate, XPCVerb.remoteSet:
            let task = Task<Void, Never> { @MainActor [pendingRequests, storeProvider] in
                _ = pendingRequests.resolve(requestID, with: Self.encode(await Self.remoteResponse(verb: decoded.verb, payload: decoded.payload, store: storeProvider())))
            }
            // Nothing may end after somebody stopped `batty`. A single terminal's End is sent at once.
            if decoded.verb == XPCVerb.remoteTerminate, decoded.payload.flatMap({ try? JSONDecoder().decode(RemoteTerminateRequest.self, from: $0) })?.project != nil {
                cancel(task, whenGone: connectionID)
            }

        case XPCVerb.bellList, XPCVerb.bellClear, XPCVerb.bellJump, XPCVerb.sessionMute:
            Task { @MainActor [pendingRequests, storeProvider] in
                pendingRequests.resolve(requestID, with: Self.encode(Self.bellResponse(verb: decoded.verb, payload: decoded.payload, store: storeProvider())))
            }

        default:
            logger.error("perform: unknown verb \(decoded.verb, privacy: .public)")
            pendingRequests.resolve(requestID, with: Self.unknownVerbResponse(decoded.verb))
        }
    }

    // MARK: - Command wait (#0668)

    private struct WaitProbe: Decodable { let wait: Bool? }

    static func isCommandWait(_ request: XPCRequest) -> Bool {
        if request.verb == XPCVerb.paneWait { return true }
        guard request.verb == XPCVerb.paneSplit || request.verb == XPCVerb.tabNew,
              let payload = request.payload,
              let probe = try? JSONDecoder().decode(WaitProbe.self, from: payload)
        else { return false }
        return probe.wait == true
    }

    /// Runs the wait in a Task that a disconnect of the requesting CLI
    /// cancels; the command itself keeps running.
    private func startCommandWait(_ decoded: XPCRequest, requestID: UUID, connectionID: ObjectIdentifier?) {
        let task = Task { @MainActor [pendingRequests, storeProvider, clock, resolvedShell, commandWaitTab] in
            let response = await Self.commandWaitResponse(
                verb: decoded.verb,
                payload: decoded.payload,
                store: storeProvider(),
                shell: resolvedShell(),
                clock: clock,
                makeTab: commandWaitTab
            )
            pendingRequests.resolve(requestID, with: Self.encode(response))
        }
        cancel(task, whenGone: connectionID)
    }

    private func cancel(_ task: Task<Void, Never>, whenGone connectionID: ObjectIdentifier?) {
        guard let connectionID, let registry = connectionRegistry else { return }
        let token = registry.onUnregister(id: connectionID) { task.cancel() }
        guard let token else { return }
        Task {
            await task.value
            registry.removeUnregisterHandler(id: connectionID, token: token)
        }
    }

    /// `.unavailable` stands in only for a stored kind this build doesn't
    /// know, and a flagged kind (`.logs`, `.storage`) is unknown with its flag off; no
    /// request can create either. This also covers a Beta `batty` talking to
    /// a Prod app.
    static func unavailableKindRefusal(_ kind: PaneContentKind, flags: FeatureFlags) -> String? {
        kind.isOffered(flags: flags) ? nil : "unknown view kind \"\(kind.rawValue)\""
    }

    /// Why a request's Logs options (`predicate`, `level`) are refused before anything is
    /// created, or nil. The CLI checks the same rules first; this covers an MCP client or a CLI
    /// that skipped them.
    static func logsOptionsRefusal(kind: PaneContentKind, viewOptions: [String: String]?) -> String? {
        let predicate = viewOptions?[LogsPaneOptions.predicateKey]
        let level = viewOptions?[LogsPaneOptions.levelKey]
        if let refusal = LogsPaneOptions.optionsError(kind: kind, predicate: predicate, level: level) { return refusal }
        guard let predicate else { return nil }
        return LogsPaneOptions.ruleError(predicate: predicate, level: level.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default)
    }

    /// The settings a new Logs Pane starts with; nil for any other kind.
    static func logsSettings(kind: PaneContentKind, viewOptions: [String: String]?) -> LogsStreamSettings? {
        guard kind == .logs else { return nil }
        return LogsStreamSettings(
            predicate: viewOptions?[LogsPaneOptions.predicateKey] ?? "",
            level: viewOptions?[LogsPaneOptions.levelKey].flatMap(LogsQueryLevel.init(rawValue:)) ?? .default
        )
    }

    /// Why a `--server` request is refused before its name is resolved, or nil.
    static func serverRefusal(kind: PaneContentKind, viewOptions: [String: String]?) -> String? {
        guard ReadFromMenu.serverKinds.contains(kind) else { return "--server is not valid with --view \(kind.rawValue)" }
        return nil
    }

    /// Why a `--wait` request is refused before anything is created, or nil.
    @MainActor
    static func commandWaitRefusal(command: String?, kind: PaneContentKind, unique: Bool, shell: String) -> String? {
        guard let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "--wait needs a command"
        }
        guard CommandWaitShell.singleLine(command) != nil else {
            return "--wait needs a single-line command"
        }
        guard kind == .terminal else { return "--wait needs a terminal pane" }
        guard !unique else { return "--wait cannot be combined with --unique" }
        guard CommandWaitShell.supportsShellIntegration(shell) else {
            return "--wait needs bash or zsh; the default shell is \(CommandWaitShell.basename(shell)), which has no shell integration in Batty"
        }
        return nil
    }

    /// Why a `--notify` request is refused before anything is created, or nil.
    static func commandNotifyRefusal(command: String?, kind: PaneContentKind) -> String? {
        guard let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "--notify needs a command"
        }
        guard kind == .terminal else { return "--notify needs a terminal pane" }
        return nil
    }

    @MainActor
    static func commandWaitResponse(
        verb: String,
        payload: Data?,
        store: AppStateStore,
        shell: String,
        clock: any SchedulingClock,
        makeTab: @MainActor (TabRuntime) -> any CommandWaitTab
    ) async -> XPCResponse {
        let decoder = JSONDecoder()
        switch verb {
        case XPCVerb.paneSplit:
            guard let payload, let request = try? decoder.decode(PaneSplitRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed pane split request")
            }
            guard let timeout = commandWaitTimeout(request.waitTimeoutSeconds) else {
                return XPCResponse(ok: false, error: invalidWaitTimeoutError(request.waitTimeoutSeconds))
            }
            if let refusal = unavailableKindRefusal(request.kind ?? .terminal, flags: store.featureFlags)
                ?? logsOptionsRefusal(kind: request.kind ?? .terminal, viewOptions: request.viewOptions)
                ?? commandWaitRefusal(command: request.command, kind: request.kind ?? .terminal, unique: request.unique == true, shell: shell)
                ?? (request.notify == true ? commandNotifyRefusal(command: request.command, kind: request.kind ?? .terminal) : nil) {
                logger.error("perform paneSplit --wait: refused: \(refusal, privacy: .public)")
                return XPCResponse(ok: false, error: refusal)
            }
            guard let targetPaneID = request.paneID ?? store.focusedPaneIDFallback() else {
                return XPCResponse(ok: false, error: "no pane to split")
            }
            let direction = SplitDirection(rawValue: request.direction.rawValue) ?? .horizontal
            guard let newPaneID = store.splitPane(id: targetPaneID, direction: direction, command: nil, workingDirectory: request.workingDirectory, kind: .terminal, openedByAgent: true),
                  let tab = store.terminalPane(id: newPaneID)?.tabs.first
            else {
                return XPCResponse(ok: false, error: "unknown pane id")
            }
            let waitTab = makeTab(tab)
            if request.notify == true { waitTab.armCommandExitNotice(for: request.command ?? "") }
            let outcome = await runCommandWait(request.command ?? "", on: waitTab, timeout: timeout, clock: clock)
            guard let outcome else { return XPCResponse(ok: false, error: "wait cancelled: client disconnected") }
            logger.info("perform paneSplit --wait -> pane=\(newPaneID, privacy: .public) result=\(outcome.result.rawValue, privacy: .public)")
            return encodeReply(PaneSplitReply(paneID: newPaneID, created: true, tabID: tab.id, exitCode: outcome.exitCode, durationMs: outcome.durationMs, waitResult: outcome.result))
        case XPCVerb.tabNew:
            guard let payload, let request = try? decoder.decode(TabNewRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed tab new request")
            }
            guard let timeout = commandWaitTimeout(request.waitTimeoutSeconds) else {
                return XPCResponse(ok: false, error: invalidWaitTimeoutError(request.waitTimeoutSeconds))
            }
            if let refusal = commandWaitRefusal(command: request.command, kind: .terminal, unique: false, shell: shell)
                ?? (request.notify == true ? commandNotifyRefusal(command: request.command, kind: .terminal) : nil) {
                logger.error("perform tabNew --wait: refused: \(refusal, privacy: .public)")
                return XPCResponse(ok: false, error: refusal)
            }
            guard let targetPaneID = request.paneID ?? store.focusedPaneIDFallback() else {
                return XPCResponse(ok: false, error: "no pane to target")
            }
            let created = store.newTabForXPC(paneID: targetPaneID, sourceTabID: request.sourceTabID, command: nil, workingDirectory: request.workingDirectory, background: request.background ?? false)
            switch created {
            case .unknownPane:
                return XPCResponse(ok: false, error: "unknown pane id")
            case .notTerminal:
                return XPCResponse(ok: false, error: "pane is not a terminal pane")
            case let .created(sessionID, paneID, tabID):
                guard let tab = store.tabRuntime(id: tabID) else {
                    return XPCResponse(ok: false, error: "unknown tab id")
                }
                let waitTab = makeTab(tab)
                if request.notify == true { waitTab.armCommandExitNotice(for: request.command ?? "") }
                let outcome = await runCommandWait(request.command ?? "", on: waitTab, timeout: timeout, clock: clock)
                guard let outcome else { return XPCResponse(ok: false, error: "wait cancelled: client disconnected") }
                logger.info("perform tabNew --wait -> tab=\(tabID, privacy: .public) result=\(outcome.result.rawValue, privacy: .public)")
                return encodeReply(TabNewReply(sessionID: sessionID, paneID: paneID, tabID: tabID, exitCode: outcome.exitCode, durationMs: outcome.durationMs, waitResult: outcome.result))
            }
        case XPCVerb.paneWait:
            guard let payload, let request = try? decoder.decode(PaneWaitRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed pane wait request")
            }
            guard let timeout = commandWaitTimeout(request.waitTimeoutSeconds) else {
                return XPCResponse(ok: false, error: invalidWaitTimeoutError(request.waitTimeoutSeconds))
            }
            let found: (sessionID: UUID, paneID: UUID, tab: TabRuntime)
            switch store.commandTab(paneID: request.paneID, tabID: request.tabID) {
            case let .success(value): found = value
            case let .failure(error): return XPCResponse(ok: false, error: error.message)
            }
            guard found.tab.commandRun.phase != .none else {
                return XPCResponse(ok: false, error: "tab \(found.tab.id.uuidString) has no command that Batty knows of")
            }
            let run = found.tab.commandRun
            if run.asksHelper {
                await store.hostRestore.refreshCommands(store: store, limit: Self.helperAnswerLimit, clock: clock)
            }
            if run.phase == .unknown, !run.asksHelper {
                return XPCResponse(ok: false, error: Self.unknownCommandMessage(found.tab))
            }
            let waitTab = makeTab(found.tab)
            let waiting = Task { @MainActor in
                await CommandWaiter.wait(on: waitTab, timeout: timeout, startTimeout: .seconds(CommandWaitDefaults.startTimeoutSeconds), clock: clock)
            }
            var follow: Task<Void, Never>?
            func startFollowing() {
                guard follow == nil else { return }
                follow = followInHelper(found.tab, store: store, clock: clock) { waiting.cancel() }
            }
            if run.asksHelper { startFollowing() }
            // The helper can also be lost during the wait.
            let lost = run.addObserver { if $0 == .unknown { startFollowing() } }
            defer {
                run.removeObserver(lost)
                follow?.cancel()
            }
            let outcome = await withTaskCancellationHandler { await waiting.value } onCancel: { waiting.cancel() }
            if outcome == .timedOut || outcome == .cancelled, !Task.isCancelled, run.phase == .unknown {
                return XPCResponse(ok: false, error: Self.unknownCommandMessage(found.tab))
            }
            guard let fields = waitFields(outcome) else { return XPCResponse(ok: false, error: "wait cancelled: client disconnected") }
            logger.info("perform paneWait -> tab=\(found.tab.id, privacy: .public) result=\(fields.result.rawValue, privacy: .public)")
            return encodeReply(PaneWaitReply(sessionID: found.sessionID, paneID: found.paneID, tabID: found.tab.id, exitCode: fields.exitCode, durationMs: fields.durationMs, waitResult: fields.result, command: found.tab.commandRun.command))
        default:
            return XPCResponse(ok: false, error: "unknown verb: \(verb)")
        }
    }

    /// How long a reply waits for the terminal helper: less than the 3 s
    /// `batty pane state` waits for its reply.
    static let helperAnswerLimit: Duration = .seconds(2)
    static let helperAskInterval: Duration = .seconds(2)

    /// While a `pane wait` waits on a Tab that isn't attached, asks the helper
    /// whether its command ended. `onNoAnswer` when that can't be learned any more.
    @MainActor
    private static func followInHelper(_ tab: TabRuntime, store: AppStateStore, clock: any SchedulingClock, onNoAnswer: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak tab, weak store] in
            while !Task.isCancelled {
                await clock.sleep(for: helperAskInterval)
                guard !Task.isCancelled, let store, let run = tab?.commandRun else { return }
                if run.asksHelper { await store.hostRestore.refreshCommands(store: store, limit: helperAnswerLimit, clock: clock) }
                if run.phase == .unknown, !run.asksHelper {
                    onNoAnswer()
                    return
                }
            }
        }
    }

    @MainActor
    private static func unknownCommandMessage(_ tab: TabRuntime) -> String {
        let message = "Batty can't tell whether the command of tab \(tab.id.uuidString) still runs"
        return tab.commandRun.asksHelper ? message + ": its terminal helper hasn't answered yet; try again" : message + ", since Batty was reopened or lost its terminal helper"
    }

    /// ``paneStateResponse(payload:store:)``, after asking the helper about a
    /// command that nothing else tells about.
    @MainActor
    static func currentPaneStateResponse(payload: Data?, store: AppStateStore, clock: any SchedulingClock) async -> XPCResponse {
        if let request = payload.flatMap({ try? JSONDecoder().decode(PaneStateRequest.self, from: $0) }),
           case let .success(found) = store.commandTab(paneID: request.paneID, tabID: request.tabID, forState: true),
           found.tab.commandRun.asksHelper {
            await store.hostRestore.refreshCommands(store: store, limit: helperAnswerLimit, clock: clock)
        }
        return paneStateResponse(payload: payload, store: store)
    }

    /// `pane state` (#0710): what `tab.commandRun` holds. Only reads.
    @MainActor
    static func paneStateResponse(payload: Data?, store: AppStateStore) -> XPCResponse {
        guard let payload, let request = try? JSONDecoder().decode(PaneStateRequest.self, from: payload) else {
            return XPCResponse(ok: false, error: "malformed pane state request")
        }
        switch store.commandTab(paneID: request.paneID, tabID: request.tabID, forState: true) {
        case let .failure(error):
            return XPCResponse(ok: false, error: error.message)
        case let .success(found):
            guard found.tab.commandRun.phase != .unknown else {
                return XPCResponse(ok: false, error: unknownCommandMessage(found.tab))
            }
            let server = store.serverEntry(terminalTabID: found.tab.id).map(store.serverListItem)
            return encodeReply(paneStateReply(sessionID: found.sessionID, paneID: found.paneID, tab: found.tab, server: server))
        }
    }

    /// `pane output`: the last lines of a Tab an agent opened. Only reads;
    /// logs carry counts, never the text.
    @MainActor
    static func paneOutputResponse(payload: Data?, store: AppStateStore) -> XPCResponse {
        guard let payload, let request = try? JSONDecoder().decode(PaneOutputRequest.self, from: payload) else {
            return XPCResponse(ok: false, error: "malformed pane output request")
        }
        let tail = request.tail ?? PaneOutputLimits.defaultLines
        guard (1 ... PaneOutputLimits.maximumLines).contains(tail) else {
            return XPCResponse(ok: false, error: "tail must be between 1 and \(PaneOutputLimits.maximumLines)")
        }
        switch store.agentTab(paneID: request.paneID, tabID: request.tabID) {
        case let .failure(error):
            return XPCResponse(ok: false, error: error.message)
        case let .success(found):
            switch found.tab.readOutput(tail: tail) {
            case let .failure(error):
                logger.info("perform paneOutput -> tab=\(found.tab.id, privacy: .public) \(String(describing: error), privacy: .public)")
                return XPCResponse(ok: false, error: outputErrorMessage(error, tab: found.tab))
            case let .success(read):
                let state = commandRunState(found.tab.commandRun.phase)
                let bytes = read.lines.reduce(0) { $0 + $1.utf8.count }
                logger.info("perform paneOutput -> tab=\(found.tab.id, privacy: .public) state=\(state.name.rawValue, privacy: .public) lines=\(read.lines.count, privacy: .public) bytes=\(bytes, privacy: .public)")
                return encodeReply(PaneOutputReply(sessionID: found.sessionID, paneID: found.paneID, tabID: found.tab.id, state: state.name, exitCode: state.exitCode, lines: read.lines, truncated: read.truncated))
            }
        }
    }

    @MainActor
    private static func outputErrorMessage(_ error: TabOutputError, tab: TabRuntime) -> String {
        let message: String
        switch error {
        case .readFailed: return "could not read tab \(tab.id.uuidString)"
        case .notShown: message = "tab \(tab.id.uuidString) hasn't been shown since Batty was opened, so its text can't be read yet"
        case .notArrived: message = "the text of tab \(tab.id.uuidString) hasn't arrived yet; try again"
        case .notConnected: message = "tab \(tab.id.uuidString) isn't connected to its terminal and has no text"
        }
        // The id comes from the server and goes into a command that an agent may run.
        guard let terminalID = tab.remote?.terminalID, ChannelRequest.isTerminalID(terminalID) else { return message }
        return message + "; batty remote output \(terminalID) reads it on the server"
    }

    static func commandRunState(_ phase: CommandRunPhase) -> (name: CommandRunStateName, exitCode: Int?) {
        switch phase {
        // `unknown` has no name of its own: an older `batty` couldn't read one.
        case .none, .unknown: return (.none, nil)
        case .pending: return (.pending, nil)
        case .running: return (.running, nil)
        case let .exited(exitCode, _, _): return (.exited, exitCode)
        case .notRun: return (.notRun, nil)
        }
    }

    @MainActor
    static func paneStateReply(sessionID: UUID, paneID: UUID, tab: TabRuntime, server: ServerListItem? = nil) -> PaneStateReply {
        let format = Date.ISO8601FormatStyle()
        let command = tab.commandRun.command
        switch tab.commandRun.phase {
        case .none, .unknown:
            return PaneStateReply(sessionID: sessionID, paneID: paneID, tabID: tab.id, state: .none, server: server)
        case .pending:
            return PaneStateReply(sessionID: sessionID, paneID: paneID, tabID: tab.id, state: .pending, command: command)
        case let .running(startedAt):
            return PaneStateReply(sessionID: sessionID, paneID: paneID, tabID: tab.id, state: .running, command: command, startedAt: startedAt.formatted(format))
        case let .exited(exitCode, durationNanos, endedAt):
            let startedAt = endedAt.flatMap { endedAt in durationNanos.map { endedAt.addingTimeInterval(-Double($0) / 1_000_000_000).formatted(format) } }
            return PaneStateReply(sessionID: sessionID, paneID: paneID, tabID: tab.id, state: .exited, command: command, exitCode: exitCode, durationMs: durationNanos.map { Int($0 / 1_000_000) }, startedAt: startedAt, endedAt: endedAt?.formatted(format))
        case .notRun:
            return PaneStateReply(sessionID: sessionID, paneID: paneID, tabID: tab.id, state: .notRun, command: command)
        }
    }

    /// The wire timeout as a `Duration`, or nil when `WaitTimeout` rejects it.
    /// Never trust the client: converting infinity or `1e300` to `Int` traps.
    private static func commandWaitTimeout(_ seconds: Double?) -> Duration? {
        WaitTimeout.duration(seconds ?? CommandWaitDefaults.timeoutSeconds)
    }

    private static func invalidWaitTimeoutError(_ seconds: Double?) -> String {
        "wait timeout " + (WaitTimeout.validationError(seconds ?? CommandWaitDefaults.timeoutSeconds) ?? "is out of range")
    }

    /// nil when the wait was cancelled.
    @MainActor
    private static func runCommandWait(
        _ command: String,
        on waitTab: any CommandWaitTab,
        timeout: Duration,
        clock: any SchedulingClock
    ) async -> (result: CommandWaitResult, exitCode: Int?, durationMs: Int?)? {
        let line = CommandWaitShell.singleLine(command) ?? command
        let outcome = await CommandWaiter.run(line, on: waitTab, timeout: timeout, startTimeout: .seconds(CommandWaitDefaults.startTimeoutSeconds), clock: clock)
        return waitFields(outcome)
    }

    /// The reply fields for a wait outcome; nil when the wait was cancelled.
    static func waitFields(_ outcome: CommandWaitOutcome) -> (result: CommandWaitResult, exitCode: Int?, durationMs: Int?)? {
        switch outcome {
        case let .exited(exitCode, durationNanos):
            return (.exited, exitCode, durationNanos.map { Int($0 / 1_000_000) })
        case .timedOut: return (.timedOut, nil, nil)
        case .shellNotReady: return (.shellNotReady, nil, nil)
        case .notStarted: return (.notStarted, nil, nil)
        case .tabClosed: return (.tabClosed, nil, nil)
        case .cancelled: return nil
        }
    }

    private static func encodeReply<T: Encodable>(_ reply: T) -> XPCResponse {
        guard let data = try? JSONEncoder().encode(reply) else {
            return XPCResponse(ok: false, error: "failed to encode reply")
        }
        return XPCResponse(ok: true, payload: data)
    }

    /// The `server` verbs (#0648, #0692). A waited verb replies once the
    /// server listens or stops running, or the bound passes on `clock`,
    /// with `waitResult` set.
    @MainActor
    static func serverResponse(verb: String, payload: Data?, store: AppStateStore, clock: any SchedulingClock) async -> XPCResponse {
        let decoder = JSONDecoder()
        let result: Result<ServerXPCResult, ServerXPCError>
        var wait = false
        var timeout: Double = 60
        switch verb {
        case XPCVerb.serverStart:
            guard let payload, let request = try? decoder.decode(ServerStartRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed server start request")
            }
            if let error = refusedWaitTimeout(request.wait, request.waitTimeoutSeconds) { return error }
            if let error = await store.checkPort(start: request) {
                result = .failure(error)
            } else {
                result = store.startServerForXPC(request)
            }
            wait = request.wait ?? false
            timeout = request.waitTimeoutSeconds ?? timeout
        case XPCVerb.serverWait:
            return await serverWaitResponse(payload: payload, store: store, clock: clock)
        case XPCVerb.serverShare:
            guard let payload, let request = try? decoder.decode(ServerShareRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed server share request")
            }
            if let error = refusedWaitTimeout(request.wait, request.waitTimeoutSeconds) { return error }
            result = await store.shareServerForXPC(request)
            wait = request.wait ?? false
            timeout = request.waitTimeoutSeconds ?? timeout
        case XPCVerb.serverList:
            switch store.listServersForXPC() {
            case .failure(let error):
                return XPCResponse(ok: false, error: error.message)
            case .success(let reply):
                guard let data = try? JSONEncoder().encode(reply) else {
                    return XPCResponse(ok: false, error: "failed to encode server list")
                }
                return XPCResponse(ok: true, payload: data)
            }
        case XPCVerb.serverServe:
            guard let payload, let request = try? decoder.decode(ServerServeRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed server serve request")
            }
            if let error = refusedWaitTimeout(request.wait, request.waitTimeoutSeconds) { return error }
            result = await store.serveStaticForXPC(request)
            wait = request.wait ?? false
            timeout = request.waitTimeoutSeconds ?? timeout
        case XPCVerb.serverTailnet:
            guard let payload, let request = try? decoder.decode(ServerTailnetRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed server tailnet request")
            }
            result = await store.tailnetServerForXPC(request)
        default:
            guard let payload, let request = try? decoder.decode(ServerControlRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed server request")
            }
            switch verb {
            case XPCVerb.serverStop: result = store.stopServerForXPC(request)
            case XPCVerb.serverUnshare: result = store.unshareServerForXPC(request)
            default:
                if let error = refusedWaitTimeout(request.wait, request.waitTimeoutSeconds) { return error }
                if let error = await store.checkPort(restart: request) {
                    result = .failure(error)
                } else {
                    result = store.restartServerForXPC(request)
                }
                wait = request.wait ?? false
                timeout = request.waitTimeoutSeconds ?? timeout
            }
        }
        let outcome: ServerXPCResult
        switch result {
        case .failure(let error):
            logger.error("perform \(verb, privacy: .public): \(error.message, privacy: .public)")
            return XPCResponse(ok: false, error: error.message)
        case .success(let value):
            outcome = value
        }
        if verb == XPCVerb.serverStop || verb == XPCVerb.serverRestart || verb == XPCVerb.serverStart {
            if let error = await outcome.operation?.value {
                logger.error("perform \(verb, privacy: .public): \(error, privacy: .public)")
                return XPCResponse(ok: false, error: error)
            }
            if verb == XPCVerb.serverRestart, let error = outcome.entry.lastError {
                return XPCResponse(ok: false, error: error)
            }
        }
        var waitResult: ServerWaitResult?
        if wait {
            let state = await Self.firstState(outcome.entry, clock: clock, timeout: timeout, where: Self.serverWaitEnds)
            waitResult = Self.waitResult(for: state, listed: store.servers.entry(id: outcome.entry.id) != nil)
        }
        var reply = store.serverReply(outcome)
        reply.waitResult = waitResult
        guard let replyData = try? JSONEncoder().encode(reply) else {
            return XPCResponse(ok: false, error: "failed to encode server reply")
        }
        logger.info("perform \(verb, privacy: .public) -> server=\(outcome.entry.id, privacy: .public) created=\(outcome.created, privacy: .public)")
        return XPCResponse(ok: true, payload: replyData)
    }

    /// A waited server verb ends once the server listens or stops running.
    static func serverWaitEnds(_ state: ServerEntryState) -> Bool {
        if case .listening = state { return true }
        return !state.isRunning
    }

    /// The reply once the bound passes. A single match that reached an
    /// ending state in the same turn is reported as ended, so a timed-out
    /// reply never carries a listening server.
    @MainActor
    static func serverWaitTimedOutReply(store: AppStateStore, matcher: (ServerEntry) -> Bool) -> ServerWaitReply {
        let matches = store.servers.entries.filter(matcher)
        if matches.count == 1, let entry = matches.first, serverWaitEnds(entry.state) {
            return ServerWaitReply(waitResult: waitResult(for: entry.state), server: store.serverListItem(entry), exitCode: exitCode(for: entry.state))
        }
        return ServerWaitReply(waitResult: .timedOut, server: matches.first.map(store.serverListItem))
    }

    static func exitCode(for state: ServerEntryState) -> Int? {
        switch state {
        case .crashed(let code): code
        case .stopped(let code, _): code
        default: nil
        }
    }

    /// The reply's `waitResult` for the state a wait ended in. A server that
    /// left the list is `stopped` unless it crashed; nil (the bound passed)
    /// and a still-running state are `timedOut`.
    static func waitResult(for state: ServerEntryState?, listed: Bool = true) -> ServerWaitResult {
        if case .crashed? = state { return .exited }
        if state != nil, !listed { return .stopped }
        switch state {
        case .listening?: return .listening
        case .crashed?: return .exited
        case .stopped?: return .stopped
        case nil, .starting?, .stopping?: return .timedOut
        }
    }

    private static func refusedWaitTimeout(_ wait: Bool?, _ seconds: Double?) -> XPCResponse? {
        guard wait == true, let seconds, let error = WaitTimeout.validationError(seconds) else { return nil }
        return XPCResponse(ok: false, error: "wait timeout \(error)")
    }

    /// `server wait` (#0756): one bound on `clock` covers both waiting for a
    /// matching server to appear and waiting for it to listen or end.
    @MainActor
    static func serverWaitResponse(payload: Data?, store: AppStateStore, clock: any SchedulingClock) async -> XPCResponse {
        guard let payload, let request = try? JSONDecoder().decode(ServerWaitRequest.self, from: payload) else {
            return XPCResponse(ok: false, error: "malformed server wait request")
        }
        let seconds = request.waitTimeoutSeconds ?? 60
        guard let duration = WaitTimeout.duration(seconds) else {
            return XPCResponse(ok: false, error: "wait timeout " + (WaitTimeout.validationError(seconds) ?? "is out of range"))
        }
        let matcher: (ServerEntry) -> Bool
        switch store.serverWaitMatcher(request) {
        case .failure(let error): return XPCResponse(ok: false, error: error.message)
        case .success(let value): matcher = value
        }
        enum Ending { case timedOut, ambiguous([ServerEntry]), ended(ServerEntry, ServerEntryState) }
        var worker: Task<Void, Never>?
        var timer: Task<Void, Never>?
        let ending: Ending = await withCheckedContinuation { (continuation: CheckedContinuation<Ending, Never>) in
            var resumed = false
            func finish(_ value: Ending) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            worker = Task { @MainActor in
                let matches = await store.servers.waitForEntries(where: matcher)
                guard !Task.isCancelled else { return }
                guard matches.count == 1, let entry = matches.first else {
                    if !matches.isEmpty { finish(.ambiguous(matches)) }
                    return
                }
                let state = await entry.waitForState(Self.serverWaitEnds)
                guard !Task.isCancelled else { return }
                finish(.ended(entry, state))
            }
            timer = Task { @MainActor in
                await clock.sleep(for: duration)
                finish(.timedOut)
            }
        }
        worker?.cancel()
        timer?.cancel()
        let reply: ServerWaitReply
        switch ending {
        case .ambiguous(let entries):
            return XPCResponse(ok: false, error: ServerXPCError.ambiguousName(request.name ?? "", entries.map(\.id)).message)
        case .timedOut:
            reply = Self.serverWaitTimedOutReply(store: store, matcher: matcher)
        case .ended(let entry, let state):
            let result = Self.waitResult(for: state, listed: store.servers.entry(id: entry.id) != nil)
            reply = ServerWaitReply(waitResult: result, server: store.serverListItem(entry), exitCode: Self.exitCode(for: state))
        }
        logger.info("perform serverWait -> \(reply.waitResult.rawValue, privacy: .public)")
        return encodeReply(reply)
    }

    /// The first state matching `predicate`, or nil once `timeout` passes on
    /// `clock`, whichever comes first. nil at once for a timeout
    /// `WaitTimeout` rejects.
    @MainActor
    static func firstState(_ content: ServerEntry, clock: any SchedulingClock, timeout: Double, where predicate: @escaping (ServerEntryState) -> Bool) async -> ServerEntryState? {
        guard let duration = WaitTimeout.duration(timeout) else { return nil }
        var waiter: Task<Void, Never>?
        var timer: Task<Void, Never>?
        let state: ServerEntryState? = await withCheckedContinuation { (continuation: CheckedContinuation<ServerEntryState?, Never>) in
            var resumed = false
            func finish(_ value: ServerEntryState?) {
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            waiter = Task { @MainActor in
                let state = await content.waitForState(predicate)
                finish(state)
            }
            timer = Task { @MainActor in
                await clock.sleep(for: duration)
                finish(nil)
            }
        }
        waiter?.cancel()
        timer?.cancel()
        return state
    }

    private static func unknownVerbResponse(_ verb: String) -> Data {
        encode(XPCResponse(ok: false, error: "unknown verb: \(verb)"))
    }

    /// Answers every in-flight `perform` call with the termination sentinel.
    /// Called from `AppXPCCoordinator.prepareForTermination()`, synchronously,
    /// before the process actually exits.
    func shutdown() {
        pendingRequests.terminateAll()
    }

    /// #0145: long-lived streaming verb. The CLI sends a `WatchSubscriptionRequest`
    /// JSON-encoded as `Data`; we decode it, register a reply block with the shared
    /// event watcher (`AppEventWatcher`), and keep the connection alive until shutdown.
    nonisolated func watch(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        guard let subscriptionRequest = try? JSONDecoder().decode(WatchSubscriptionRequest.self, from: request) else {
            logger.error("watch: failed to decode subscription request")
            reply(Self.encode(XPCResponse(ok: false, error: "malformed watch subscription request")))
            return
        }

        let events = subscriptionRequest.events ?? WatchEventType.allNames

        // Wrap reply block so events travel over XPC.
        let wrappedBlock: @Sendable (WatchEventPayload) -> Void = { eventData in
            if let data = try? JSONEncoder().encode(eventData) {
                reply(data)
            } else {
                logger.error("watch: failed to encode event payload")
            }
        }

        Task { @MainActor [pendingRequests, storeProvider] in
            let subID = AppEventWatcher.shared.subscribe(events: events, replyBlock: wrappedBlock)
            logger.info("watch subscription started id=\(subID, privacy: .public)")

            if subscriptionRequest.sendTopoSnapshot {
                let store = storeProvider()
                let snapshot = store.topologyPayload(includeDimensions: false)
                // #0439: label the snapshot with the same window
                // `defaultTargetWindow()` would act on, not always
                // `windows.first` — falls back to `.first` only if that
                // window somehow isn't in the snapshot (unreachable in
                // practice: the snapshot is built from the same `windows`
                // array `defaultTargetWindow()` reads).
                let targetWindowID = store.defaultTargetWindow()?.id.value
                let targetWindow = snapshot.windows.first { $0.id == targetWindowID } ?? snapshot.windows.first

                guard let firstSession = targetWindow?.sessions.first else {
                    return
                }

                let snapshotEvent = WatchEventPayload(
                    type: "topology_snapshot",
                    sessionID: firstSession.id,
                    targetPaneID: nil,
                    tabID: nil
                )

                guard let data = try? JSONEncoder().encode(snapshotEvent) else { return }
                reply(data)

                logger.info("watch: topology snapshot sent for session \(firstSession.id, privacy: .public)")
            }

            _ = pendingRequests.register { _ in }
        }

        return
    }

    /// How much longer than the limit an open that the user has answered may
    /// take: its waits for folders and servers, and less than the 10 seconds
    /// that the CLI adds to the limit.
    nonisolated static let answeredProjectOpenSeconds = 8

    private static func encode(_ response: XPCResponse) -> Data {
        (try? JSONEncoder().encode(response)) ?? Data()
    }

    // Instance logger. Line 7 of the file declares `nonisolated private let logger` for the same
    // category. Both properties are reachable from unrelated call sites in the same file.
}

/// One in-flight `projectOpen`: its timer, which any end stops, and the open
/// that the timer ends.
@MainActor
private final class ProjectOpenWaiter {
    var name: String
    var openID: UUID?
    var timeoutTask: Task<Void, Never>?
    /// The caller has its answer, so nothing may open for it any more.
    var isOver = false

    init(name: String) {
        self.name = name
    }

    func end() {
        isOver = true
        timeoutTask?.cancel()
    }
}
