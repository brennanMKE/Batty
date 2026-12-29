// AppStateStore+ProgramRequests.swift

import BattyChannelCore
import Foundation
import GatewayProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProgramRequests")

enum ProgramChangePreparation {
    /// This Batty can't perform the verb.
    case unsupported
    case invalid(String)
    /// Everything is already as asked, so there is nothing to do.
    case unchanged(ChannelJSON?)
    /// It can't be done now. Why, in Batty's words: never anything the program didn't send.
    case failed(String)
    case perform(ProgramChangePerformer)
    /// The change takes the Tab that the answer goes out on, so it comes after the answer. The
    /// closure says whether it was made.
    case answerFirst(ChannelJSON?, then: @MainActor () -> Bool)
}

/// Sends an answer, then says whether it has gone to the server.
typealias ProgramAnswerConfirmer = @MainActor (Data, @escaping @MainActor (Bool) -> Void) -> Void

/// Calls back once: at once, or when a picture has been downloaded.
typealias ProgramChangePerformer = @MainActor (@escaping @MainActor (RemoteRequestOutcome) -> Void) -> Void

/// Answers requests from programs in remote terminals. The server is untrusted: an answer covers
/// only the Session of the Tab the request arrived on, and is built field by field, so nothing
/// about other Sessions, other Tabs or this Mac's folders goes out.
extension AppStateStore {
    /// The verbs answered here; `hello` lists exactly these. Any other is `unsupported`.
    nonisolated static let programRequestVerbs: [ChannelVerb] = [
        .hello, .id, .list, .sessionInfo, .notify, .projectCreate, .projectEdit, .projectList, .projectOpen, .sessionRename, .sessionSet, .tabRename,
        .backgroundApply, .backgroundList, .sessionRemind, .reminderList, .reminderCancel,
        .sessionMute, .sessionUnmute, .terminalShow, .tabNew, .sessionNew, .paneClose, .paneSplit,
        .paneFocus, .tabFocus, .sessionFocus, .paneHide, .paneShow,
        .bellList, .bellClear, .bellJump, .tabClose, .sessionClose,
    ]

    /// Given for every Session name that the user or a Project didn't set.
    static let withheldSessionName = "Session"

    /// The encoded answer to a request that arrived on `tabID`'s stream, or nil when nothing may
    /// be sent. A verb that changes or shows something is `unsupported` here; those go through
    /// `receiveProgramRequest`. Only `notify` and `pane.close` write observed state, so call it from an event. The target never
    /// comes from the selection or focus.
    func answerProgramRequest(
        _ request: Result<ValidatedChannelRequest, ChannelRefusal>,
        from tabID: UUID,
        policy: RemoteProgramRequestPolicy,
        mac: String = ServerShortName.thisMacName()
    ) -> Data? {
        guard let location = controllingLocation(ofTab: tabID), let remote = location.tab.remote else {
            logger.notice("program request: tab=\(tabID, privacy: .public) doesn't control a remote terminal; not answered")
            return nil
        }

        let id: UUID?
        let verb: ChannelVerb?
        switch request {
        case .success(let validated): (id, verb) = (validated.id, validated.action.verb)
        case .failure(let refusal): (id, verb) = (refusal.id, nil)
        }

        let answer: ChannelAnswer
        if policy == .never {
            answer = ChannelAnswer(id: id, status: .off)
        } else {
            answer = programAnswer(to: request, at: location, server: remote.server,
                                   mac: RemoteTerminalBridge.shownMacName(mac), policy: policy)
        }
        return Self.encodedProgramAnswer(answer, verb: verb, tabID: tabID)
    }

    /// What `tab`'s bridge says about a request. The only caller of `receiveProgramRequest`, so
    /// that nothing happens for a request that wasn't claimed: Belfry may have withdrawn it, or its
    /// stream may be gone, while it was on its way here. The setting is read for each request.
    /// Event-origin only.
    func programRequestChanged(_ event: RemoteProgramRequestEvent, on tab: TabRuntime) {
        switch event {
        case .ready(let request):
            guard let bridge = tab.remoteBridge, let pin = tab.remote?.server.pin, bridge.claimProgramRequest(request.key) else {
                logger.notice("program request: tab=\(tab.id, privacy: .public) ended before it was looked at")
                return
            }
            var confirmed: ProgramAnswerConfirmer?
            if bridge.confirmsProgramAnswers {
                confirmed = { [weak bridge] data, sent in
                    guard let bridge else { return sent(false) }
                    bridge.answerProgramRequest(request.key, data, sent: sent)
                }
            }
            receiveProgramRequest(
                request.message, from: tab.id, key: request.key, isBrief: request.isBrief,
                policy: RemoteHostRequestPolicyStore.programPolicy(pin: pin, defaults: preferences), confirmed: confirmed
            ) { [weak bridge] data in bridge?.answerProgramRequest(request.key, data) }
        case .cancelled(let key):
            cancelProgramRequest(id: key, from: tab.id)
        case .withdrawn:
            tab.remote?.requestOffers.withdraw()
            endProgramOpens { $0.tabID == tab.id }
        }
    }

    /// Takes a request that arrived on `tabID`'s stream. Every verb is done or answered without a
    /// question.
    /// `answer` runs at most once, and never when nothing may be sent; the bridge may have answered
    /// by then. `confirmed` answers instead where the change comes after the answer; without it such a
    /// change is refused. `isBrief`: the program waits only seconds. `key` is what `cancelProgramRequest` names it by; without one, the request's own
    /// id. Event-origin only.
    func receiveProgramRequest(
        _ request: Result<ValidatedChannelRequest, ChannelRefusal>,
        from tabID: UUID,
        key: UUID? = nil,
        isBrief: Bool = false,
        policy: RemoteProgramRequestPolicy,
        mac: String = ServerShortName.thisMacName(),
        confirmed: ProgramAnswerConfirmer? = nil,
        answer: @escaping @MainActor (Data) -> Void
    ) {
        guard case .success(let validated) = request,
              policy.decision(for: validated.action.verb.kind) == .perform,
              let location = controllingLocation(ofTab: tabID),
              let remote = location.tab.remote
        else {
            if let data = answerProgramRequest(request, from: tabID, policy: policy, mac: mac) { answer(data) }
            return
        }

        let verb = validated.action.verb
        let macName = RemoteTerminalBridge.shownMacName(mac)
        func encoded(_ status: ChannelStatus, field: String? = nil, result: ChannelJSON? = nil, message: String? = nil) -> Data? {
            let reply = status == .off
                ? ChannelAnswer(id: validated.id, status: .off)
                : ChannelAnswer(id: validated.id, status: status, field: field, result: result, message: message,
                                ignored: validated.ignored.isEmpty ? nil : validated.ignored,
                                app: RemoteTerminalBridge.appName, mac: macName)
            return Self.encodedProgramAnswer(reply, verb: verb, tabID: tabID)
        }
        func send(_ status: ChannelStatus, field: String? = nil, result: ChannelJSON? = nil, message: String? = nil) {
            if let data = encoded(status, field: field, result: result, message: message) { answer(data) }
        }
        /// False when there were too many, which it has answered then.
        func isAdmitted() -> Bool {
            guard let seconds = admitProgramChange(verb, pin: remote.server.pin, clock: remote.requestOffers.clock) else { return true }
            let what = verb.savesProject ? "Projects saved" : verb.movesFocus ? "focus changes" : "changes"
            send(.failed, message: "too many \(what) from this server; try again in \(seconds) s")
            return false
        }

        func pass(_ reply: RemoteRequestReply) {
            switch reply {
            case .outcome(.ok(let result, let message)): send(.ok, result: result, message: message)
            case .outcome(.failed(let why)): send(.failed, message: why)
            case .outcome(.declined): send(.declined)
            case .busy: send(.busy)
            case .off: send(.off)
            }
        }

        switch validated.action {
        case .terminalShow(let show) where programPlace(show.pane, forTab: show.placement == .tab, at: location) == nil:
            return send(.invalid, field: "pane")
        case .tabNew(let new) where programPlace(new.pane, forTab: true, at: location) == nil:
            return send(.invalid, field: "pane")
        case .terminalShow(let show):
            // `pane split` sends this too and waits long, so a request that waits only seconds is `terminal show`.
            return showForProgram(show, opening: isBrief || show.placement == .tab ? nil : .pane(show.placement == .down ? .vertical : .horizontal),
                                  requestID: key ?? validated.id, at: location, comesForward: true,
                                  limit: isBrief || show.placement == .tab ? Self.programShowLimit : nil, answer: { pass($0) })
        case .tabNew(let new):
            return showForProgram(new.show, opening: .tab(isBackground: new.isBackground),
                                  requestID: key ?? validated.id, at: location, answer: { pass($0) })
        case .sessionNew(let new):
            return showForProgram(new.show, opening: .session, requestID: key ?? validated.id, at: location, answer: { pass($0) })
        default: break
        }

        switch preparation(of: validated, requestID: key ?? validated.id, at: location, pin: remote.server.pin) {
        case .unsupported: send(.unsupported)
        case .invalid(let field): send(.invalid, field: field)
        case .unchanged(let result): send(.ok, result: result)
        case .failed(let why): send(.failed, message: why)
        case .perform(let perform):
            guard isAdmitted() else { return }
            perform { pass(.outcome($0)) }
        case .answerFirst(let result, then: _):
            guard let confirmed else { return send(.failed, message: Self.programCloseUnconfirmed) }
            guard isAdmitted(), let data = encoded(.ok, result: result) else { return }
            confirmed(data) { [weak self] isSent in
                // The user may have changed anything since, so all of it is looked at again, and only what the
                // answer says is closed.
                guard let self, isSent, let location = controllingLocation(ofTab: tabID), let pin = location.tab.remote?.server.pin,
                      case .answerFirst(let now, let change) = preparation(of: validated, requestID: key ?? validated.id, at: location, pin: pin), now == result, change()
                else {
                    logger.notice("program request: verb=\(verb.rawValue, privacy: .public) tab=\(tabID, privacy: .public) not done after its answer, sent=\(isSent, privacy: .public)")
                    return
                }
            }
        }
    }

    /// Belfry lets a terminal's programs send 20 requests a minute. This holds also for a server
    /// that doesn't, and for all of its terminals together.
    static let programChangeLimit = 60
    static let programChangeWindow = Duration.seconds(60)

    /// Inside the limit above: each one writes the Projects file, and can sync.
    static let programProjectSaveLimit = 10

    /// Inside the limit above: each one interrupts the user.
    static let programFocusLimit = 6

    /// Counts a change, or returns the seconds until the server may make one.
    private func admitProgramChange(_ verb: ChannelVerb, pin: String, clock: any SchedulingClock) -> Int? {
        let now = clock.uptime
        func recent(_ times: [Duration]?) -> [Duration] { (times ?? []).filter { now - $0 < Self.programChangeWindow } }
        /// Until there is room for one more.
        func wait(_ recent: [Duration], limit: Int) -> Duration? {
            recent.count < limit ? nil : Self.programChangeWindow - (now - recent[recent.count - limit])
        }
        let changes = recent(recentProgramChanges[pin])
        let saves = recent(recentProgramProjectSaves[pin])
        let focuses = recent(recentProgramFocuses[pin])
        let waits = [wait(changes, limit: Self.programChangeLimit), verb.savesProject ? wait(saves, limit: Self.programProjectSaveLimit) : nil,
                     verb.movesFocus ? wait(focuses, limit: Self.programFocusLimit) : nil]
        if let longest = waits.compactMap(\.self).max() { return Int((longest / .seconds(1)).rounded(.up)) }
        recentProgramChanges[pin] = changes + [now]
        if verb.savesProject { recentProgramProjectSaves[pin] = saves + [now] }
        if verb.movesFocus { recentProgramFocuses[pin] = focuses + [now] }
        return nil
    }

    /// Counts one of the focus changes above for an open that brings its Session to the front. False
    /// when there were too many.
    func admitsProgramFocus(pin: String, clock: any SchedulingClock) -> Bool {
        let now = clock.uptime
        let recent = recentProgramFocuses[pin, default: []].filter { now - $0 < Self.programChangeWindow }
        guard recent.count < Self.programFocusLimit else { return false }
        recentProgramFocuses[pin] = recent + [now]
        return true
    }

    /// The request was withdrawn before it had an answer.
    func cancelProgramRequest(id: UUID, from tabID: UUID) {
        windows.lazy.compactMap { $0.locate(tabID: tabID) }.first?.tab.remote?.requestOffers.cancel(requestID: id)
        endProgramOpens { $0.requestID == id && $0.tabID == tabID }
    }

    /// Call when the setting changes. A request still being looked up ends when it becomes Never.
    func programPolicyChanged(pin: String, policy: RemoteProgramRequestPolicy) {
        guard policy == .never else { return }
        for tab in remoteTabs() where tab.remote?.server.pin == pin { tab.remote?.requestOffers.turnOff() }
        endProgramOpens(with: .declined) { $0.server.pin == pin }
    }

    private func preparation(
        of request: ValidatedChannelRequest, requestID: UUID, at location: WindowRuntime.BellLocation, pin: String
    ) -> ProgramChangePreparation {
        if let field = Self.foreignField(of: request, at: location, pin: pin) { return .invalid(field) }
        return prepareProgramChange(request.action, requestID: requestID, callerFolder: request.callerFolder, at: location)
    }

    private static func foreignField(
        of request: ValidatedChannelRequest, at location: WindowRuntime.BellLocation, pin: String
    ) -> String? {
        let visible = location.session.tree.allPanes.flatMap { visibleTabs(in: $0, pin: pin) }
        return request.foreignField(session: location.session.id, tabs: Set(visible.map(\.id)))
    }

    /// Where `tabID` is, when it is a remote Tab that controls its terminal.
    func controllingLocation(ofTab tabID: UUID) -> WindowRuntime.BellLocation? {
        guard let location = windows.lazy.compactMap({ $0.locate(tabID: tabID) }).first,
              location.tab.remote?.connection == .live(.controller)
        else { return nil }
        return location
    }

    private func programAnswer(
        to request: Result<ValidatedChannelRequest, ChannelRefusal>,
        at location: WindowRuntime.BellLocation,
        server: RemoteServerRef,
        mac: String?,
        policy: RemoteProgramRequestPolicy
    ) -> ChannelAnswer {
        let app = RemoteTerminalBridge.appName
        let validated: ValidatedChannelRequest
        switch request {
        case .failure(let refusal): return ChannelAnswer(refusal: refusal, app: app, mac: mac)
        case .success(let value): validated = value
        }

        func answer(_ status: ChannelStatus, field: String? = nil, result: ChannelJSON? = nil, message: String? = nil) -> ChannelAnswer {
            ChannelAnswer(id: validated.id, status: status, field: field, result: result, message: message,
                          ignored: validated.ignored.isEmpty ? nil : validated.ignored, app: app, mac: mac)
        }

        let verb = validated.action.verb
        guard Self.programRequestVerbs.contains(verb), policy.decision(for: verb.kind) == .answer else {
            return answer(.unsupported)
        }
        let session = location.session
        if let field = Self.foreignField(of: validated, at: location, pin: server.pin) {
            return answer(.invalid, field: field)
        }

        let result: ChannelJSON?
        switch validated.action {
        case .hello:
            result = try? ChannelJSON(encoding: ChannelHello(handled: Self.programRequestVerbs))
        case .id:
            result = try? ChannelJSON(encoding: ChannelIdentity(
                sessionID: session.id, paneID: location.pane.id, tabID: location.tab.id, server: server.name))
        case .list, .sessionInfo:
            result = try? ChannelJSON(encoding: channelSession(session, pin: server.pin, asking: validated.callerFolder.map { AskingFolder(tabID: location.tab.id, folder: $0) })
                .fitted(keeping: location.tab.id))
        case .projectList:
            switch programProjectList(for: server) {
            case .listed(let list): result = try? ChannelJSON(encoding: list)
            case .failed(let why): return answer(.failed, message: why)
            }
        case .backgroundList(let set):
            result = try? ChannelJSON(encoding: programBackgroundList(set: set))
        case .reminderList:
            result = try? ChannelJSON(encoding: programReminderList(of: session, pin: server.pin))
        case .notify(let notify):
            if let seconds = location.tab.remote?.admitNotification() {
                return answer(.failed, message: "too many notifications from this terminal; try again in \(seconds) s")
            }
            guard case .posted(let reply) = recordCLINotification(
                tabID: notify.tab ?? location.tab.id, title: notify.title, body: notify.body, playSound: notify.sound)
            else { return answer(.failed) }
            if let bellID = reply.bellID { noteProgramBell(bellID, from: server.pin) }
            result = try? ChannelJSON(encoding: reply)
        case .bellList(let list):
            result = try? ChannelJSON(encoding: programBellList(list, of: session, pin: server.pin).fitted())
        case .paneClose(let terminalID):
            result = try? ChannelJSON(encoding: ChannelPaneClosed(
                closed: closeProgramTerminal(terminalID, openedBy: location.tab) || closeProgramView(terminalID, openedBy: location.tab)))
        case .projectCreate, .projectEdit, .projectOpen, .sessionRename, .sessionSet, .tabRename, .backgroundApply, .sessionRemind, .reminderCancel,
             .sessionMute, .terminalShow, .tabNew, .sessionNew, .paneSplit, .focus, .paneVisibility,
             .bellClear, .bellJump, .tabClose, .sessionClose:
            return answer(.unsupported)
        }
        guard let result else { return answer(.failed) }
        return answer(.ok, result: result)
    }

    private static func encodedProgramAnswer(_ answer: ChannelAnswer, verb: ChannelVerb?, tabID: UUID) -> Data? {
        var answer = answer
        var data = try? answer.encoded()
        if data == nil {
            answer.status = .failed
            answer.result = nil
            data = try? answer.encoded()
        }
        logger.info("program request: verb=\(verb?.rawValue ?? "none", privacy: .public) tab=\(tabID, privacy: .public) outcome=\(answer.status.rawValue, privacy: .public)")
        return data
    }

    /// The only Tabs a server may learn about: those on that server. A view Pane's Tab is a
    /// placeholder, so it is neither listed nor counted. Compares pins, since a name can repeat.
    static func visibleTabs(in pane: PaneRuntime, pin: String) -> [TabRuntime] {
        guard pane.kind == .terminal else { return [] }
        return pane.tabs.filter { $0.remote?.server.pin == pin }
    }

    private func channelSession(_ session: SessionRuntime, pin: String, asking: AskingFolder?) -> ChannelSession {
        let panes = session.tree.allPanes.map { pane in
            let tabs = Self.visibleTabs(in: pane, pin: pin)
            return ChannelSession.Pane(
                id: pane.id,
                kind: pane.kind.rawValue,
                isHidden: pane.isHidden,
                tabs: tabs.map { tab in
                    ChannelSession.Tab(id: tab.id, title: Self.channelTitle(of: tab), workingDirectory: Self.serverFolder(of: tab, asking: asking),
                                       isActive: tab.id == pane.activeTabID)
                },
                otherTabs: pane.kind == .terminal ? pane.tabs.count - tabs.count : 0
            )
        }
        return ChannelSession(
            id: session.id,
            name: channelName(of: session, pin: pin),
            color: channelColor(of: session, pin: pin),
            symbol: channelSymbol(of: session, pin: pin),
            project: lookIsGiven(.name, of: session, to: pin) ? session.projectID.flatMap { projectStore.project(id: $0)?.name } : nil,
            panes: panes
        )
    }

    /// Batty chooses an automatic name, color or symbol by looking folders up on this Mac, and the
    /// server can choose the folder. So only what the user or a Project set is given. Everything
    /// else gets one fixed answer, because an answer that varied would tell what was found.
    func channelName(of session: SessionRuntime, pin: String) -> String {
        session.titleOverride && lookIsGiven(.name, of: session, to: pin) ? session.title : Self.withheldSessionName
    }

    private func channelColor(of session: SessionRuntime, pin: String) -> String? {
        guard lookIsGiven(.color, of: session, to: pin), session.projectID != nil || session.colorOverride,
              SessionColor.allCases.indices.contains(session.colorIndex) else { return nil }
        return "\(SessionColor.allCases[session.colorIndex])"
    }

    private func channelSymbol(of session: SessionRuntime, pin: String) -> String? {
        guard lookIsGiven(.symbol, of: session, to: pin), session.projectID != nil || session.symbolOverride,
              let name = Self.drawnSymbolName(of: session) else { return nil }
        return ProjectSymbol.curated(systemName: name)?.rawValue ?? name
    }

    /// Whether the server with `pin` may learn this part of the Session's look. What came from a
    /// Project goes only to a server that the user opened the Project on, or saved it from a Session
    /// there. Nothing tells whether a name or color of a Project's Session is the user's own, so there
    /// all of it is withheld.
    func lookIsGiven(_ part: SessionLook, of session: SessionRuntime, to pin: String) -> Bool {
        guard let projectID = session.projectID else { return session.formerProjectLook.isDisjoint(with: part) }
        guard let project = projectStore.project(id: projectID) else { return false }
        return session.remoteOverride?.serverKeyHash == pin || project.hosts[pin] != nil
    }

    /// The chip's title without an AI name. Those are made by reading the reported folder on this
    /// Mac, and the server chooses which folder it reports.
    static func channelTitle(of tab: TabRuntime) -> String {
        TabTitleFormatter.chipTitle(for: tab, usesSuggestedName: false)
    }

    static func serverFolder(of tab: TabRuntime, asking: AskingFolder? = nil) -> String? {
        [tab.workingDirectory, tab.remote?.metadata?.workingDirectory].lazy.compactMap(\.self).first { !$0.isEmpty }
            ?? SessionTerminalHome.remoteFolder(of: tab, asking: asking)
    }
}
